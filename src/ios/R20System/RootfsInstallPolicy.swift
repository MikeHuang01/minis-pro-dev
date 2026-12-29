import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// RootFS install state. Absence of a directory is the ONLY state that permits
/// first-time installation. A present tree that cannot be read must wait for
/// protected data, never fall through to an automatic destructive repair.
enum R20RootfsInstallState: Equatable {
    case missing
    case ready(arch: String)
    case inaccessible(errno: Int32, at: String)
    case incomplete(missing: String)
    case incompatible(found: String, expected: String)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var isMissing: Bool {
        if case .missing = self { return true }
        return false
    }
}

enum R20RootfsInspection {
    static let expectedArch = "aarch64"
    static let archTag = ".arch"

    /// Uses lstat/stat/read errors instead of FileManager.fileExists (which
    /// folds EACCES and EIO into false). A symlink is deliberately NOT accepted:
    /// callers must stop without following or replacing it.
    static func inspect(root: URL, expectedArch: String = expectedArch) -> R20RootfsInstallState {
        var rootStat = stat()
        if lstat(root.path, &rootStat) != 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return .missing }
            return .inaccessible(errno: code, at: "root")
        }
        guard (rootStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return .incomplete(missing: "root-not-real-directory")
        }
        let data = root.appendingPathComponent("data", isDirectory: true)
        var dataStat = stat()
        if lstat(data.path, &dataStat) != 0 {
            let code = errno
            if code == ENOENT { return .incomplete(missing: "data") }
            return .inaccessible(errno: code, at: "data")
        }
        guard (dataStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return .incomplete(missing: "data-not-real-directory")
        }
        let metadata = root.appendingPathComponent("meta.db", isDirectory: false)
        var metaStat = stat()
        if lstat(metadata.path, &metaStat) != 0 {
            let code = errno
            if code == ENOENT { return .incomplete(missing: "meta.db") }
            return .inaccessible(errno: code, at: "meta.db")
        }
        guard (metaStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            return .incomplete(missing: "meta.db-not-real-file")
        }
        let tagURL = root.appendingPathComponent(archTag, isDirectory: false)
        let fd = open(tagURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return .incomplete(missing: archTag) }
            return .inaccessible(errno: code, at: archTag)
        }
        defer { close(fd) }
        var tagStat = stat()
        guard fstat(fd, &tagStat) == 0 else {
            return .inaccessible(errno: errno, at: archTag)
        }
        guard (tagStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            return .incomplete(missing: "arch-not-real-file")
        }
        // A tag is tiny (aarch64 + whitespace). Refuse an unbounded or special
        // file instead of reading an arbitrary blob into memory.
        guard tagStat.st_size > 0, tagStat.st_size <= 256 else {
            if tagStat.st_size == 0 { return .incomplete(missing: "arch-empty") }
            return .incompatible(found: "oversized", expected: expectedArch)
        }
        var bytes = [UInt8](repeating: 0, count: Int(tagStat.st_size))
        var offset = 0
        while offset < bytes.count {
            let total = bytes.count
            let got = bytes.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress!.advanced(by: offset), total - offset)
            }
            if got < 0 {
                if errno == EINTR { continue }
                return .inaccessible(errno: errno, at: archTag)
            }
            if got == 0 { break }
            offset += got
        }
        guard offset == bytes.count,
              let raw = String(bytes: bytes, encoding: .utf8) else {
            return .inaccessible(errno: EIO, at: archTag)
        }
        let found = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !found.isEmpty else { return .incomplete(missing: "arch-empty") }
        guard found == expectedArch else {
            return .incompatible(found: found, expected: expectedArch)
        }
        return .ready(arch: found)
    }
}

/// Foundation-only state machine for the root replacement journal. The live
/// manager owns the filesystem mutations; this type owns the ordering rules and
/// is independently executable in the standalone harness.
enum R20RootfsTransactionPhase: String, Codable, Equatable {
    case prepared
    case oldMoved
    case installed
    case verified
}

struct R20RootfsTransactionRecord: Codable, Equatable {
    let schema: Int
    let id: String
    let phase: R20RootfsTransactionPhase
    let hadOldTree: Bool
    let oldTreeName: String?
    let stageName: String

    init(schema: Int = 1, id: String, phase: R20RootfsTransactionPhase,
         hadOldTree: Bool, oldTreeName: String?, stageName: String) {
        self.schema = schema
        self.id = id
        self.phase = phase
        self.hadOldTree = hadOldTree
        self.oldTreeName = oldTreeName
        self.stageName = stageName
    }

    func advanced(to next: R20RootfsTransactionPhase) -> R20RootfsTransactionRecord {
        R20RootfsTransactionRecord(schema: schema, id: id, phase: next,
                                  hadOldTree: hadOldTree, oldTreeName: oldTreeName,
                                  stageName: stageName)
    }
}

enum R20RootfsRecoveryAction: Equatable {
    case none
    case keepCommittedNewTree(archiveOld: Bool)
    case restoreOldTree
    case waitForData
}

enum R20RootfsRecovery {
    /// A missing journal is not permission to mutate anything. With a journal,
    /// any uncertainty (unreadable target, missing old tree, malformed names)
    /// preserves BOTH trees for explicit maintenance rather than guessing.
    static func action(for record: R20RootfsTransactionRecord?,
                       targetIsReadableReady: Bool,
                       targetPresent: Bool,
                       oldTreePresent: Bool) -> R20RootfsRecoveryAction {
        guard let record else { return .none }
        guard record.schema == 1, !record.id.isEmpty, !record.stageName.isEmpty,
              record.stageName.hasPrefix(".r20-rootfs-stage-"),
              record.oldTreeName.map({ $0.hasPrefix(".r20-rootfs-old-") }) ?? !record.hadOldTree else {
            return .waitForData
        }
        if record.hadOldTree && !oldTreePresent && targetPresent {
            // oldMoved is durable before rename, but a crash can occur just
            // after the old tree disappeared unexpectedly. Never overwrite
            // the remaining tree on uncertainty.
            return targetIsReadableReady ? .waitForData : .waitForData
        }
        switch record.phase {
        case .prepared:
            // Before oldMoved the original target must still be the old tree;
            // a ready target means this record is stale or was already committed.
            if targetIsReadableReady { return .keepCommittedNewTree(archiveOld: false) }
            return record.hadOldTree && oldTreePresent ? .restoreOldTree : .waitForData
        case .oldMoved, .installed:
            // A kill between rename(stage,target) and writing 'installed' is
            // indistinguishable from oldMoved; inspect the target, not the phase.
            if targetIsReadableReady { return .keepCommittedNewTree(archiveOld: record.hadOldTree) }
            if record.hadOldTree && oldTreePresent { return .restoreOldTree }
            return .waitForData
        case .verified:
            return targetIsReadableReady ? .keepCommittedNewTree(archiveOld: record.hadOldTree) : .waitForData
        }
    }
}
