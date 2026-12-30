import Foundation
import SQLite3

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// R20 storage kernel. Pure Foundation + SQLite: it is linked into the app and
// into the standalone storage harness. Nothing here chooses a data domain from
// UI state or from which singleton happens to exist.

enum R20StorageError: Error, LocalizedError, Equatable {
    case invalidArgument(String)
    case unsafePath(String)
    case securityAttribute(String)
    case databaseClosed
    case database(String)
    case generationStale
    case sessionClosed
    case expired
    case notFound
    case cancelled
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let message): return "Invalid storage argument: \(message)"
        case .unsafePath(let message): return "Unsafe storage path: \(message)"
        case .securityAttribute(let message): return "Storage protection verification failed: \(message)"
        case .databaseClosed: return "Storage database is closed"
        case .database(let message): return "Storage database error: \(message)"
        case .generationStale: return "The caller's session generation is no longer current"
        case .sessionClosed: return "The session is closing or closed"
        case .expired: return "The session has expired"
        case .notFound: return "No such private session"
        case .cancelled: return "The storage operation was cancelled"
        case .io(let message): return "Storage I/O error: \(message)"
        }
    }
}

/// SQLite's sentinel destructor. `nil` means SQLITE_STATIC: SQLite would retain
/// a pointer to temporary Swift storage, which is not safe past the bind call.
let r20SQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Copy-on-bind for ordinary legacy TEXT values. Passing -1 deliberately keeps
/// the existing C-string semantics for old columns (an embedded NUL terminates
/// that value); use `r20BindTextPreservingNUL` for new length-checked fields.
@discardableResult
func r20BindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) -> Int32 {
    var rc: Int32 = SQLITE_MISUSE
    value.withCString { pointer in
        rc = sqlite3_bind_text(stmt, index, pointer, -1, r20SQLiteTransient)
    }
    return rc
}

/// Explicit-length bind for a field whose reader also uses sqlite3_column_bytes.
/// The UTF-8 array stays alive until SQLite has made its SQLITE_TRANSIENT copy.
@discardableResult
func r20BindTextPreservingNUL(_ stmt: OpaquePointer?, _ index: Int32, _ value: String, maxBytes: Int? = nil) -> Int32 {
    let limit = max(0, min(maxBytes ?? Int.max, Int(Int32.max)))
    var bytes: [CChar] = []
    bytes.reserveCapacity(min(value.utf8.count, limit) + 1)
    var used = 0
    for byte in value.utf8 {
        if used == limit { break }
        bytes.append(CChar(bitPattern: byte))
        used += 1
    }
    return bytes.withUnsafeBufferPointer { buffer in
        sqlite3_bind_text(stmt, index, buffer.baseAddress, Int32(buffer.count), r20SQLiteTransient)
    }
}

/// Length-aware column decode. NULL stays nil; invalid UTF-8 is replaced rather
/// than trapping. Embedded NUL bytes survive when the bind preserved them.
func r20ColumnText(_ stmt: OpaquePointer?, _ column: Int32) -> String? {
    guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
          let pointer = sqlite3_column_text(stmt, column) else { return nil }
    let count = Int(sqlite3_column_bytes(stmt, column))
    guard count > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
}

func r20ColumnInt64(_ stmt: OpaquePointer?, _ column: Int32) -> Int64 {
    sqlite3_column_int64(stmt, column)
}

enum R20SQLite {
    static func error(_ db: OpaquePointer?, _ operation: String) -> R20StorageError {
        let code = sqlite3_errcode(db)
        let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "no SQLite handle"
        return .database("\(operation) (rc=\(code)): \(message)")
    }

    static func execute(_ db: OpaquePointer?, _ sql: String, operation: String) throws {
        guard let db else { throw R20StorageError.databaseClosed }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        guard rc == SQLITE_OK else {
            let detail = errorPointer.map { String(cString: $0) } ?? "unknown"
            if let errorPointer { sqlite3_free(errorPointer) }
            throw R20StorageError.database("\(operation) (rc=\(rc)): \(detail)")
        }
    }

    static func prepare(_ db: OpaquePointer?, _ sql: String, operation: String) throws -> OpaquePointer {
        guard let db else { throw R20StorageError.databaseClosed }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let error = error(db, operation)
            sqlite3_finalize(stmt)
            throw error
        }
        return stmt
    }

    static func stepDone(_ stmt: OpaquePointer, _ db: OpaquePointer?, operation: String) throws {
        let rc = sqlite3_step(stmt)
        let finalize = sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE, finalize == SQLITE_OK else {
            throw R20StorageError.database("\(operation) (step=\(rc), finalize=\(finalize)): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "")")
        }
    }

    static func scalarInt64(_ db: OpaquePointer?, _ sql: String, operation: String, bind: ((OpaquePointer) throws -> Void)? = nil) throws -> Int64 {
        let stmt = try prepare(db, sql, operation: operation)
        do {
            if let bind { try bind(stmt) }
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else {
                if rc == SQLITE_DONE { return 0 }
                throw error(db, operation)
            }
            let value = sqlite3_column_int64(stmt, 0)
            sqlite3_finalize(stmt)
            return value
        } catch {
            sqlite3_finalize(stmt)
            throw error
        }
    }

    static func withImmediateTransaction<T>(_ db: OpaquePointer?, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard let db else { throw R20StorageError.databaseClosed }
        try execute(db, "BEGIN IMMEDIATE", operation: "begin write transaction")
        do {
            let value = try body(db)
            try execute(db, "COMMIT", operation: "commit write transaction")
            return value
        } catch {
            if sqlite3_get_autocommit(db) == 0 {
                var rollback: UnsafeMutablePointer<CChar>?
                let rc = sqlite3_exec(db, "ROLLBACK", nil, nil, &rollback)
                if let rollback { sqlite3_free(rollback) }
                if rc != SQLITE_OK {
                    // The original failure is the useful diagnosis; the caller
                    // never receives an acknowledged write after a failed commit.
                    _ = rc
                }
            }
            throw error
        }
    }
}

enum R20StoragePaths {
    static let ephemeralFolderName = "PrivateEphemeral"
    static let rootsFolderName = "Roots"
    static let stagingFolderName = "Staging"
    static let indexFolderName = "Index"

    static func homeDirectory() -> URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return library.appendingPathComponent("MinisPrivateVault", isDirectory: true)
    }

    static func defaultEphemeralBase() -> URL {
        homeDirectory().appendingPathComponent(ephemeralFolderName, isDirectory: true)
    }

    /// UUIDs are the only names this service will turn into directory paths.
    static func canonicalID(_ raw: String) -> String? {
        guard let uuid = UUID(uuidString: raw) else { return nil }
        let canonical = uuid.uuidString
        guard raw.compare(canonical, options: .caseInsensitive) == .orderedSame else { return nil }
        return canonical
    }

    static func isDescendant(_ candidate: URL, of root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let candidatePath = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
    }

    /// Relative paths accepted for per-session payload files. They may never
    /// name the database or climb through a parent/symlink.
    static func safeRelativeComponents(_ path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else {
            throw R20StorageError.unsafePath("relative payload path required")
        }
        guard !path.contains("\\"), !path.contains("\0"), !path.contains(":") else {
            throw R20StorageError.unsafePath("unexpected path separator or NUL")
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw R20StorageError.unsafePath("empty, dot or parent component")
        }
        return parts
    }
}

/// Read-only ownership probe used before any ordinary-store operation. A UUID
/// that already owns a private root must never be treated as a new ordinary
/// conversation just because the process lost its in-memory lease registry.
/// This probe grants no access and performs no filesystem mutation.
enum R20PrivateRootLocator {
    /// Returns false only when the private-root namespace and probe completed
    /// successfully and no matching root exists. Ambiguous filesystem state is
    /// treated as private ownership so ordinary sync/restore cannot fall back.
    static func mayBelongToPrivateDomain(id: String?, baseURL: URL = R20StoragePaths.defaultEphemeralBase(),
                                         fm: FileManager = .default) -> Bool {
        // Only UUID session IDs can address a private root. Other legacy IDs
        // are provably outside that namespace and remain eligible for search.
        guard let id, uuidOrNil(id) != nil else { return false }
        let roots = baseURL.standardizedFileURL
            .appendingPathComponent(R20StoragePaths.rootsFolderName, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: roots.path, isDirectory: &isDirectory) else {
            // Walk to the nearest readable existing ancestor. A missing path
            // component proves no private root can exist beneath it; an entry
            // that exists but cannot be inspected is ambiguous and rejected.
            var missing = [String]()
            var cursor = roots
            while !fm.fileExists(atPath: cursor.path) {
                missing.append(cursor.lastPathComponent)
                let parent = cursor.deletingLastPathComponent()
                guard parent.path != cursor.path else { return true }
                cursor = parent
            }
            guard !missing.isEmpty,
                  (try? fm.contentsOfDirectory(atPath: cursor.path)) != nil else { return true }
            return false
        }
        guard isDirectory.boolValue, !R20StoragePaths.isSymbolicLink(roots),
              let entries = try? fm.contentsOfDirectory(atPath: roots.path) else { return true }
        let target = UUID(uuidString: id)!.uuidString.lowercased()
        for name in entries where UUID(uuidString: name)?.uuidString.lowercased() == target {
            let candidate = roots.appendingPathComponent(name, isDirectory: true)
            var isRootDirectory: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isRootDirectory),
                  isRootDirectory.boolValue, !R20StoragePaths.isSymbolicLink(candidate) else { return true }
            return true
        }
        return false
    }

    static func hasRoot(id: String?, baseURL: URL = R20StoragePaths.defaultEphemeralBase(),
                        fm: FileManager = .default) -> Bool {
        guard let id, uuidOrNil(id) != nil else { return false }
        let roots = baseURL.standardizedFileURL
            .appendingPathComponent(R20StoragePaths.rootsFolderName, isDirectory: true)
        var names = [id]
        if let uuid = UUID(uuidString: id) {
            names.append(uuid.uuidString)
            names.append(uuid.uuidString.lowercased())
        }
        for name in Set(names) {
            let root = roots.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: root.path, isDirectory: &isDirectory),
               isDirectory.boolValue,
               !R20StoragePaths.isSymbolicLink(root) {
                return true
            }
        }
        return false
    }

    private static func uuidOrNil(_ raw: String) -> UUID? { UUID(uuidString: raw) }
}

/// iOS file protection / backup exclusion. The requirement is deliberately
/// verified rather than set-and-forget. On the Windows/Linux harness these
/// Darwin-only resource keys do not exist; the harness tests the file and SQLite
/// invariants, and reports platform protection as unexecuted there.
enum R20PlatformSecurity {
    static func hardenDirectory(_ url: URL, fm: FileManager = .default) throws {
        #if os(iOS)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try harden(url, fm: fm)
        #else
        // The non-Apple harness still needs real directories for file/SQLite
        // isolation. Apple backup/protection resource checks run only on iOS.
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    static func harden(_ url: URL, fm: FileManager = .default) throws {
        #if os(iOS)
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutable.setResourceValues(values)
            try fm.setAttributes([
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
                .posixPermissions: 0o700,
            ], ofItemAtPath: url.path)
        } catch {
            throw R20StorageError.securityAttribute("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        let actual = try? url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard actual?.isExcludedFromBackup == true else {
            throw R20StorageError.securityAttribute("backup exclusion not readable")
        }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let protection = attrs?[.protectionKey] as? FileProtectionType
        #if targetEnvironment(simulator)
        // The Simulator accepts the protection attribute on write but does not
        // persist or report a protection class back. Keep enforcing what it can
        // actually prove: backup exclusion was verified above and the hardened
        // POSIX mode must read back as exactly 0700. A protection class the
        // Simulator does report still has to match the requested class.
        if let protection {
            guard protection == .completeUntilFirstUserAuthentication else {
                throw R20StorageError.securityAttribute("file protection not verified")
            }
        } else {
            let posix = (attrs?[.posixPermissions] as? NSNumber)?.intValue
            guard posix == 0o700 else {
                throw R20StorageError.securityAttribute("file protection not verified")
            }
        }
        #else
        guard protection == .completeUntilFirstUserAuthentication else {
            throw R20StorageError.securityAttribute("file protection not verified")
        }
        #endif
        #else
        _ = url
        _ = fm
        #endif
    }

    static func hardenRegularFiles(in directory: URL, fm: FileManager = .default) throws {
        #if os(iOS)
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else {
            throw R20StorageError.securityAttribute("cannot enumerate private directory")
        }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw R20StorageError.securityAttribute("symlink in private directory")
            }
            if values.isRegularFile == true { try harden(url, fm: fm) }
        }
        #else
        _ = directory
        _ = fm
        #endif
    }
}

/// Atomic, fsynced replacement for small metadata files. On Apple platforms the
/// temporary file inherits hardened-directory protection and is hardened before
/// it can become visible under the final name.
enum R20AtomicFile {
    static func write(_ data: Data, to url: URL, fm: FileManager = .default) throws {
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: [])
            #if os(iOS)
            try R20PlatformSecurity.harden(tmp, fm: fm)
            #endif
            let handle = try FileHandle(forUpdating: tmp)
            do {
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            #if canImport(Darwin) || canImport(Glibc)
            let rc = rename(tmp.path, url.path)
            guard rc == 0 else {
                throw R20StorageError.io("atomic rename failed errno=\(errno)")
            }
            #else
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
            #endif
            #if os(iOS)
            try R20PlatformSecurity.harden(url, fm: fm)
            #endif
        } catch {
            try? fm.removeItem(at: tmp)
            if let known = error as? R20StorageError { throw known }
            throw R20StorageError.io("atomic write failed: \(error.localizedDescription)")
        }
    }
}

/// Pure tree walker shared by ordinary deletion and fork validation. Iterative:
/// a 10,000-deep chain cannot consume the call stack. Re-visiting a node is
/// reported as a back-edge rather than silently expanding corrupt parent data.
struct R20TreeWalk: Equatable, Sendable {
    let ordered: [String]
    let backEdges: [String]

    var hasCycle: Bool { !backEdges.isEmpty }
}

enum R20TreePolicy {
    static func walk(roots: [String], children: (String) -> [String]) -> R20TreeWalk {
        var visited = Set<String>()
        var ordered: [String] = []
        var backEdges: [String] = []
        var index = 0
        var queue: [String] = []
        for root in roots where !root.isEmpty {
            guard visited.insert(root).inserted else { continue }
            ordered.append(root)
            queue.append(root)
        }
        while index < queue.count {
            let node = queue[index]
            index += 1
            for child in children(node) where !child.isEmpty {
                if visited.insert(child).inserted {
                    ordered.append(child)
                    queue.append(child)
                } else {
                    backEdges.append(child)
                }
            }
        }
        return R20TreeWalk(ordered: ordered, backEdges: backEdges)
    }
}
