import Foundation
import SQLite3
import UIKit

private let logger = AppLogger(category: "AIChatVM")

// MARK: - File Tool Execution

extension AIChatViewModel {

    // MARK: - File Tool Execution
    //
    // iSH uses a fakefs format (SQLite meta.db + data/ directory).
    // File content lives at data/<linux-path> and metadata (mode, uid, gid)
    // lives in meta.db (tables: paths, stats).
    //
    // We read/write files directly via FileManager on the data/ directory,
    // then ensure metadata exists in meta.db for new files. This avoids all
    // shell escaping issues and is significantly faster than shell commands.

    struct FileToolResult {
        let output: String
        let success: Bool
    }

    /// [T-offload-placeholder-write-guard issue #374] Refuse a write whose
    /// payload is an offload placeholder rather than real content.
    ///
    /// `offloadContextIfNeeded` rewrites a historical `file_write`'s `content`
    /// argument to the `[CONTEXT OFFLOADED] … saved to: <path>` stub to reclaim
    /// the tokens. From then on that is what the model sees, so a re-issued call
    /// carries a ~130-character reference where the file body used to be — and
    /// nothing downstream could tell the difference, so the stub overwrote the
    /// user's real file and was reported as a success whose byte count matched
    /// the stub. Returns `nil` (write proceeds) for any genuine content.
    ///
    /// Leading whitespace is trimmed before the test so a payload the provider
    /// prefixed with a newline is still caught.
    static func offloadPlaceholderRefusal(
        field: String, value: String, path: String
    ) -> FileToolResult? {
        // [T-offload-stub-system-reminder issue #374] Both stub formats are
        // refused: the current <system-reminder> notice and the legacy
        // "[CONTEXT OFFLOADED]" text still present in older persisted history
        // and in sync payloads from a peer on an older build.
        guard Self.isOffloadedStub(value) else { return nil }
        let prefix = offloadedStubPrefix
        logger.warning("[FileTools] REFUSED offload-placeholder write field=\(field) path=\(path)")
        return FileToolResult(
            output: """
            Error: `\(field)` is an offload placeholder ("\(prefix) …"), not real content — \
            the original text was moved out of context to free tokens and only this reference \
            remains in the conversation. Nothing was written to \(path); the file is unchanged. \
            Use file_read on the path named inside the placeholder to recover the real content, \
            then re-issue this write with it.
            """,
            success: false
        )
    }

    /// R20 S05: resolve the root once on the actor, then walk that immutable
    /// root on a utility worker. The old synchronous `FileManager.enumerator`
    /// ran on MainActor for every shell turn. This bounded scan does not
    /// follow symbolic links; unreadable, cancelled or capped walks return
    /// `.isComplete == false`, never an empty "no files changed" answer.
    nonisolated static func scanMinisFiles(root: URL, generation: UInt64,
                                           budget: R20WorkspaceScanBudget = .default,
                                           alreadyResolved: Bool = false) async -> R20WorkspaceScanSnapshot {
        let worker = Task.detached(priority: .utility) { () -> R20WorkspaceScanSnapshot in
            if Task.isCancelled {
                return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                reason: "cancelled")
            }
            let fm = FileManager.default
            let resolvedRoot = alreadyResolved ? root : root.resolvingSymlinksInPath()
            let rootPath = resolvedRoot.standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: rootPath, isDirectory: &isDirectory), isDirectory.boolValue else {
                return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                reason: "root-unavailable")
            }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey,
                                          .isSymbolicLinkKey, .contentModificationDateKey,
                                          .fileSizeKey, .fileResourceIdentifierKey]
            var traversalFailed = false
            guard let enumerator = fm.enumerator(at: resolvedRoot,
                                                  includingPropertiesForKeys: keys,
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                  errorHandler: { _, _ in
                traversalFailed = true
                return false
            }) else {
                return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                reason: "enumerator-unavailable")
            }
            var items: [String: R20WorkspaceScanSnapshot.Item] = [:]
            var observed = 0
            while let any = enumerator.nextObject() {
                // Foundation's errorHandler stops enumeration on the first
                // unreadable child. Treat that as incomplete, not a success
                // with the remaining subtree silently missing.
                if traversalFailed {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "child-unreadable")
                }
                if Task.isCancelled {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "cancelled")
                }
                guard let fileURL = any as? URL else {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "unexpected-entry")
                }
                observed += 1
                guard observed <= budget.maxEntries else {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "entry-limit", truncated: true)
                }
                if enumerator.level > budget.maxDepth {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "depth-limit", truncated: true)
                }
                let values: URLResourceValues
                do {
                    values = try fileURL.resourceValues(forKeys: Set(keys))
                } catch {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "metadata-unreadable")
                }
                if values.isSymbolicLink == true { continue }
                guard values.isDirectory != true else { continue }
                guard values.isRegularFile == true else {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "kind-unknown")
                }
                let path = fileURL.standardizedFileURL.path
                guard path.hasPrefix(prefix) else {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "escaped-root")
                }
                let relative = String(path.dropFirst(prefix.count))
                guard !relative.isEmpty else {
                    return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                    reason: "invalid-relative-path")
                }
                let mod = values.contentModificationDate ?? Date.distantPast
                let ns = Int64(mod.timeIntervalSince1970 * 1_000_000_000)
                let fileID = values.fileResourceIdentifier.map { String(describing: $0) }
                items[relative] = R20WorkspaceScanSnapshot.Item(
                    relativePath: relative,
                    size: Int64(values.fileSize ?? 0),
                    modifiedNs: ns,
                    fileID: fileID
                )
            }
            if traversalFailed {
                return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                reason: "child-unreadable")
            }
            if Task.isCancelled {
                return R20WorkspaceScanSnapshot(generation: generation, isComplete: false,
                                                reason: "cancelled")
            }
            return R20WorkspaceScanSnapshot(generation: generation, items: items,
                                            isComplete: true, reason: nil, truncated: false)
        }
        return await withTaskCancellationHandler(operation: {
            await worker.value
        }, onCancel: {
            worker.cancel()
        })
    }

    /// Resolve a minis:// URL string to a host filesystem URL.
    /// Global dirs (memory/skills/shared) live in the App Group container;
    /// session dirs live under minisPersistentBase/<sessionId>/<host>/.
    private func resolveMinisURL(_ urlString: String) -> URL? {
        guard let url = URL(string: urlString), url.scheme == "minis",
              let host = url.host else { return nil }
        // Tolerate double-encoded links. Prefer a variant that exists on disk;
        // otherwise return the first (single-decoded) so the write path still
        // gets a valid destination for a not-yet-created file.
        // [T-fix-double-encoding]
        let base: URL
        switch host {
        case "memory": base = Self.minisMemoryPersistentDir
        case "skills": base = Self.minisSkillsPersistentDir
        case "shared": base = Self.minisSharedPersistentDir
        case "mcp-servers": base = Self.minisMcpServersPersistentDir
        default:
            guard let sid = fsSessionId else { return nil }
            base = Self.minisPersistentBase
                .appendingPathComponent(sid, isDirectory: true)
                .appendingPathComponent(host, isDirectory: true)
        }
        let subPaths = MinisURLPathDecoding.subPathCandidates(for: url)
        let candidates = subPaths.map { base.appendingPathComponent($0) }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
            ?? candidates.first
    }

    /// Convert a Linux path under /var/minis/ to a minis:// URL, or nil if not under /var/minis/.
    func linuxPathToMinisURL(_ path: String) -> String? {
        let prefix = "/var/minis/"
        guard path.hasPrefix(prefix) else { return nil }
        let rest = String(path.dropFirst(prefix.count))  // "attachments/foo.png"
        guard let slashIdx = rest.firstIndex(of: "/") else { return nil }
        let namespace = String(rest[rest.startIndex..<slashIdx])
        let filename = String(rest[rest.index(after: slashIdx)...])  // "foo.png"
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
        return "minis://\(namespace)/\(encoded)"
    }

    /// Resolve a Linux path for direct file reads (read_image, file_read, file_write).
    /// For /var/minis/ paths, queries ISHExecutionCoordinator's active bind mount table
    /// to get the actual host URL, avoiding races when mounts switch between concurrent sessions.
    /// Falls back to resolveHostPath for non-/var/minis/ paths (e.g. /tmp, /root).
    func resolvePathForDirectRead(_ linuxPath: String) async -> URL? {
        await resolveLinuxPath(linuxPath, allowDevice: true)
    }

    /// [T-device-shell] Shared resolver.
    ///
    /// `allowDevice: true` (the default for every caller) asks the device policy
    /// first when device mode is active:
    ///   `.device`  — an absolute path outside /var/minis IS the real device
    ///                path; a denied path returns nil (never a fakefs shadow).
    ///   `.hybrid`  — the device file wins when it EXISTS, otherwise the app
    ///                environment mapping is used, matching "device first, iSH
    ///                fallback" for both commands and file tools.
    /// `allowDevice: false` forces the app mapping; the /var/minis remap in
    /// `resolveToolPath` and every hybrid fallback use it so the device branch
    /// cannot run twice or override a deliberate fallback.
    func resolveLinuxPath(_ linuxPath: String, allowDevice: Bool) async -> URL? {
        if allowDevice,
           AgentRunEnvironment.usesDeviceShell,
           linuxPath.hasPrefix("/"),
           !(linuxPath == Self.minisLinuxBaseDir || linuxPath.hasPrefix(Self.minisLinuxBaseDir + "/")) {
            switch DeviceFilePolicy.readDecision(linuxPath) {
            case .allow(let url):
                if AgentRunEnvironment.isStrictlyDevice {
                    logger.notice("📂[RESOLVE-device] \(linuxPath) → \(url.path) (device mode)")
                    return url
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    logger.notice("📂[RESOLVE-device] \(linuxPath) → \(url.path) (hybrid, device file)")
                    return url
                }
                logger.notice("📂[RESOLVE-device] \(linuxPath) missing on device — trying app environment")
            case .deny(let reason):
                logger.warning("📂[RESOLVE-device] denied \(linuxPath): \(reason)")
                // Pure device mode must surface the refusal, not a fakefs copy
                // of the same path. Hybrid may still read the app environment.
                if AgentRunEnvironment.isStrictlyDevice { return nil }
            }
        }
        if linuxPath.hasPrefix("/var/minis/") || linuxPath == "/var/minis" {
            if let resolved = await ISHExecutionCoordinator.shared.hostURL(for: linuxPath) {
                let exists = FileManager.default.fileExists(atPath: resolved.path)
                logger.notice("📂[RESOLVE] \(linuxPath) → \(resolved.path) exists=\(exists) sid=\(self.sessionId ?? "nil")")
                if exists { return resolved }
                // Mount table returned a stale path — fall through to session/rootfs fallbacks
                logger.notice("📂[RESOLVE] stale mount entry, trying fallbacks…")
            }
            // Mount table has no entry — fall back to resolveMinisURL with self.sessionId
            // [T-minisurl-wrong-active-session] This calls the INSTANCE
            // overload above (String argument), which already scopes session
            // hosts to self.sessionId — do not route it through the static
            // resolver, whose activeSessionId fallback is the frontmost-UI
            // session and wrong for background agent loops.
            if let minisURL = linuxPathToMinisURL(linuxPath),
               let resolved = resolveMinisURL(minisURL) {
                let exists = FileManager.default.fileExists(atPath: resolved.path)
                logger.notice("📂[RESOLVE-sessionFallback] \(linuxPath) → \(resolved.path) exists=\(exists) sid=\(self.sessionId ?? "nil")")
                return resolved
            }
        }
        let fallback = resolveHostPath(linuxPath)
        let exists = fallback.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        logger.notice("📂[RESOLVE-hostPath] \(linuxPath) → hostPath=\(fallback?.path ?? "nil") exists=\(exists)")
        return fallback
    }

    /// Resolve a minis:// URL or /var/minis/ Linux path for direct reads.
    /// Unifies both URL schemes into a single async resolution path.
    func resolveMinisPath(_ pathOrURL: String) async -> URL? {
        if pathOrURL.hasPrefix("minis://") {
            // Convert minis:// URL to Linux path, then resolve via mount table
            guard let url = URL(string: pathOrURL), let host = url.host else { return nil }
            let subPath = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
            let linuxPath = "/var/minis/\(host)" + (subPath.isEmpty ? "" : "/\(subPath)")
            return await resolvePathForDirectRead(linuxPath)
        }
        return await resolvePathForDirectRead(pathOrURL)
    }

    // MARK: - [T-device-shell] Device-aware tool path resolution

    /// Resolve a tool path for the CURRENT runtime environment.
    ///
    /// In device mode the app's own `/var/minis/<namespace>` tree does not exist
    /// on the real filesystem, so those namespaces are translated to the app
    /// container (workspace / offloads / attachments / browser are per-session,
    /// shared / skills / memory are app-group). The translation is reported back
    /// so the caller can put `[path-remap] …` on the first line of the result.
    /// Everything else keeps the normal resolution: device paths pass straight
    /// through (realpath-checked), /var/minis keeps its iSH mapping in app mode.
    func resolveToolPath(_ linuxPath: String) async -> (url: URL?, remapNote: String?, fallbackNote: String?) {
        let isAppNamespace = linuxPath == Self.minisLinuxBaseDir
            || linuxPath.hasPrefix(Self.minisLinuxBaseDir + "/")

        // 1. Device mode + an app namespace → the app container (remapped).
        if AgentRunEnvironment.isStrictlyDevice, isAppNamespace {
            if let mapped = await resolveAppNamespacePath(linuxPath) {
                return (mapped, DeviceFilePolicy.remapNote(path: linuxPath, resolved: mapped), nil)
            }
        }

        // 2. Device-first for real device paths.
        if AgentRunEnvironment.usesDeviceShell, linuxPath.hasPrefix("/"), !isAppNamespace {
            switch DeviceFilePolicy.readDecision(linuxPath) {
            case .allow(let url):
                if AgentRunEnvironment.isStrictlyDevice {
                    return (url, nil, nil)
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    return (url, nil, nil)
                }
                let appURL = await resolveLinuxPath(linuxPath, allowDevice: false)
                return (appURL, nil,
                        "[fallback: app] \(linuxPath) does not exist on the device — read through the app environment instead.")
            case .deny(let reason):
                if AgentRunEnvironment.isStrictlyDevice {
                    // The denial itself was already reported by
                    // `DeviceFilePolicy.readDenialMessage`; nothing to resolve.
                    return (nil, nil, nil)
                }
                let appURL = await resolveLinuxPath(linuxPath, allowDevice: false)
                return (appURL, nil,
                        "[fallback: app] the device refused \(linuxPath) (\(reason)) — read through the app environment instead.")
            }
        }

        // 3. Default: app namespace in device mode (remap note) or app mode.
        let resolved = await resolveLinuxPath(linuxPath, allowDevice: false)
        return (resolved, DeviceFilePolicy.remapNote(path: linuxPath, resolved: resolved), nil)
    }

    /// Write-side twin of `resolveToolPath`: uses `writeDecision` (the narrower
    /// allowlist) so a hybrid-mode write goes to the DEVICE when the target is
    /// an allowed device path, instead of quietly landing in the fakefs.
    ///
    /// A denied device write target never falls back here: `writeDenialMessage`
    /// has already refused the call, because "wrote it somewhere else and said
    /// success" is exactly the false success this feature must not produce.
    func resolveToolWritePath(_ linuxPath: String) async -> (url: URL?, remapNote: String?) {
        let isAppNamespace = linuxPath == Self.minisLinuxBaseDir
            || linuxPath.hasPrefix(Self.minisLinuxBaseDir + "/")
        if AgentRunEnvironment.isStrictlyDevice, isAppNamespace {
            if let mapped = await resolveAppNamespacePath(linuxPath) {
                return (mapped, DeviceFilePolicy.remapNote(path: linuxPath, resolved: mapped))
            }
        }
        if AgentRunEnvironment.usesDeviceShell, linuxPath.hasPrefix("/"), !isAppNamespace {
            if case .allow(let url) = DeviceFilePolicy.writeDecision(linuxPath) {
                return (url, nil)
            }
        }
        let resolved = await resolveLinuxPath(linuxPath, allowDevice: false)
        return (resolved, DeviceFilePolicy.remapNote(path: linuxPath, resolved: resolved))
    }

    /// `/var/minis/<namespace>/…` → real app-container URL. Prefers the live
    /// mount table (the same directory when the kernel is booted) and falls back
    /// to the per-session / app-group mapping the minis:// scheme already uses.
    private func resolveAppNamespacePath(_ linuxPath: String) async -> URL? {
        if let mounted = await ISHExecutionCoordinator.shared.hostURL(for: linuxPath),
           FileManager.default.fileExists(atPath: mounted.path) {
            return mounted
        }
        if let minisURL = linuxPathToMinisURL(linuxPath),
           let mapped = resolveMinisURL(minisURL) {
            return mapped
        }
        return nil
    }

    // MARK: - [T-device-shell] Directory listing

    /// `file_read` on a directory lists it instead of failing on EISDIR:
    /// name, type, size and POSIX permissions, which is what navigating the real
    /// device filesystem needs. Works in every environment (a fakefs directory
    /// lists too) — the device environment is just where it matters.
    static func directoryListing(at url: URL, linuxPath: String) -> String {
        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: url.path)
        } catch {
            return "Error: cannot list \(linuxPath) (\(url.path)): \(error.localizedDescription). "
                + "The sandbox may not expose this directory — try its parent, or run "
                + "`ls -la \(linuxPath)` via shell_execute."
        }

        var rows: [(type: String, mode: String, size: String, name: String)] = []
        for name in names.sorted() {
            let child = url.appendingPathComponent(name)
            let attributes: [FileAttributeKey: Any] =
                (try? fm.attributesOfItem(atPath: child.path)) ?? [:]
            let fileType = attributes[.type] as? FileAttributeType
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0

            let typeChar: String
            if fileType == .typeDirectory { typeChar = "d" }
            else if fileType == .typeSymbolicLink { typeChar = "l" }
            else if fileType == .typeCharacterSpecial { typeChar = "c" }
            else if fileType == .typeBlockSpecial { typeChar = "b" }
            else if fileType == .typeSocket { typeChar = "s" }
            else { typeChar = "-" }

            var displayName = name
            if typeChar == "l",
               let destination = try? fm.destinationOfSymbolicLink(atPath: child.path) {
                displayName += " -> " + destination
            }
            let sizeBytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let sizeText = typeChar == "d" ? "-" : humanSize(sizeBytes)
            rows.append((typeChar, posixModeString(permissions, typeChar: typeChar),
                         sizeText, displayName))
        }

        var lines: [String] = []
        lines.append("[dir] \(linuxPath) (\(rows.count) entries)")
        if url.path != linuxPath {
            lines.append("resolved: \(url.path)")
        }
        lines.append("")
        for row in rows {
            let size = row.size.padding(toLength: 10, withPad: " ", startingAt: 0)
            lines.append("\(row.type)  \(row.mode)  \(size)\(row.name)")
        }
        let directoryCount = rows.filter { $0.type == "d" }.count
        lines.append("")
        lines.append("[\(rows.count) entries · \(rows.count - directoryCount) files · \(directoryCount) dirs]")
        return lines.joined(separator: "\n")
    }

    /// `drwxr-xr-x` style string from a POSIX permission bitmask.
    static func posixModeString(_ permissions: Int, typeChar: String) -> String {
        let bits: [(Int, String)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        var out = typeChar
        for (bit, character) in bits {
            out += (permissions & bit) != 0 ? character : "-"
        }
        return out
    }

    /// 1.2 KB style size for listings.
    static func humanSize(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 { return "\(bytes) B" }
        return String(format: "%.1f %@", value, units[index])
    }

    /// Resolve a Linux path (e.g. /tmp/test.py) to the host URL under data/.
    /// Returns nil for invalid paths.
    func resolveHostPath(_ linuxPath: String) -> URL? {
        guard linuxPath.hasPrefix("/"), !linuxPath.contains("..") else { return nil }
        // Strip leading / — fix_path() convention from iSH
        let relative = String(linuxPath.dropFirst())
        if relative.isEmpty {
            return RootfsManager.shared.dataPath
        }
        return RootfsManager.shared.dataPath.appendingPathComponent(relative)
    }

    /// Ensure a path exists in meta.db so iSH can see it.
    /// SQLITE_TRANSIENT tells SQLite to copy blob data immediately.
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Bind a Linux path as a blob to a prepared statement parameter.
    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    /// Creates entries in both `stats` and `paths` tables if missing.
    func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool) {
        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Check if path already exists
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)

        if sqlite3_step(checkStmt) == SQLITE_ROW {
            return // Already exists in meta.db
        }

        // Build 16-byte ish_stat blob: mode(u32) + uid(u32) + gid(u32) + rdev(u32)
        // Regular file: S_IFREG | 0644 = 0o100644
        // Directory:    S_IFDIR | 0755 = 0o040755
        let mode: UInt32 = isDirectory ? 0o040755 : 0o100644
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = mode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        // Insert stat
        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        // Insert path with last_insert_rowid() as inode
        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    /// Ensure all ancestor directories of a path exist in meta.db.
    func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        // Create from root towards leaf
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    /// Execute a file_read tool call via direct FileManager access.
    func executeFileRead(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String else {
            return FileToolResult(output: "Error: Missing required 'path' parameter", success: false)
        }

        // [T-device-shell] Device-mode path policy (allowlist + sensitive deny).
        // Reported here so the model gets the reason instead of "Invalid path".
        if let denial = DeviceFilePolicy.readDenialMessage(for: path) {
            return FileToolResult(output: denial, success: false)
        }

        // [T-device-shell] Device-aware resolution: real device paths pass
        // through untouched, /var/minis namespaces are remapped to the app
        // container in device mode (and reported as `[path-remap] …`).
        let resolution = await resolveToolPath(path)
        let resolutionURL = resolution.url
        // A remap (device mode, /var/minis → app container) and a hybrid
        // fallback are mutually exclusive; either one is announced on line 1.
        let resolutionNote = resolution.remapNote ?? resolution.fallbackNote

        guard let hostURL = resolutionURL else {
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }
        // `var`: a hybrid-mode read retry below appends its `[fallback: app]`
        // line to the same first-line slot.
        var remapNote = resolutionNote
        // Prefix every result of this call with the `[path-remap]` /
        // `[fallback: app]` line when the path was translated or fell back
        // (requirement: first line of the tool_result).
        func noted(_ text: String) -> String {
            guard let remapNote else { return text }
            return remapNote + "\n" + text
        }

        // [T-device-shell] A directory is now listable instead of failing on
        // EISDIR. That is how the real device filesystem gets navigated.
        var isDirectoryTarget: ObjCBool = false
        if FileManager.default.fileExists(atPath: hostURL.path, isDirectory: &isDirectoryTarget),
           isDirectoryTarget.boolValue {
            return FileToolResult(output: noted(Self.directoryListing(at: hostURL, linuxPath: path)),
                                  success: true)
        }
        let offset = max(1, (dict["offset"] as? Int) ?? 1)
        let maxLines = dict["lines"] as? Int  // nil means no line limit
        // T-FILEREAD-CAP: hard upper bound on returned content length.
        // Pre-cap, the agent could ask for `max_length=1_000_000` and we'd
        // happily inline a 400 KB base64 image into a tool_result —
        // observed on Android as a 43 s StaticLayout / LineBreaker stall
        // when that 800 KB string later renders as a single message bubble.
        // Mirror the Android FileReadTool 80 KB cap so both platforms refuse
        // the same oversized reads regardless of the agent-supplied value.
        let kMaxFileReadChars = 80_000
        let requested = (dict["max_length"] as? Int) ?? Self.kMaxToolResultChars
        let maxLength = min(requested, kMaxFileReadChars)
        let direction = (dict["direction"] as? String)?.lowercased() ?? "head"

        guard FileManager.default.fileExists(atPath: hostURL.path) else {
            let hint = AgentRunEnvironment.isStrictlyDevice
                ? " (device mode — the path is the real filesystem; list the parent directory with file_read to see what exists)"
                : ""
            return FileToolResult(output: noted("Error: No such file: \(path)\(hint)"), success: false)
        }

        // [T-filetool-io-offmain] Read off the main thread with a timeout; an
        // iCloud file is downloaded first and read under file coordination.
        // A plain read() of a not-yet-downloaded iCloud file froze the main
        // thread until the watchdog killed the app (see FileToolIO).
        // `var`, not `let`: the device-shell catch below re-reads the same path
        // through the app environment when the device refuses the open (hybrid).
        // Pre-initialised so Swift's definite-initialisation analysis sees a
        // value on every path; the catch below may assign it conditionally.
        var fileData = Data()
        do {
            fileData = try await FileToolIO.run("Reading \(path)", exclusive: true, url: hostURL) { try FileToolIO.readData(hostURL, cancellation: $0) }
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] read failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error reading \(path): \(ioError)", success: false)
        } catch is CancellationError {
            // A stopped task must not fall through to the hybrid app retry.
            throw CancellationError()
        } catch {
            // [T-device-shell] Hybrid: a stat() can succeed where the sandbox
            // refuses open(). Retry once through the app environment and label
            // the result, rather than surfacing a device error the user cannot
            // act on. Pure device mode never retries.
            var recoveredThroughApp = false
            if AgentRunEnvironment.current == .hybrid {
                let appURL = await resolveLinuxPath(path, allowDevice: false)
                if let appURL, appURL.path != hostURL.path,
                   let appData = try? Data(contentsOf: appURL) {
                    fileData = appData
                    recoveredThroughApp = true
                    let fallbackLine = "[fallback: app] the device refused to open \(path) "
                        + "(\(error.localizedDescription)) — read through the app environment instead."
                    remapNote = remapNote.map { $0 + "\n" + fallbackLine } ?? fallbackLine
                }
            }
            if !recoveredThroughApp {
                return FileToolResult(output: noted("Error reading \(path): \(error.localizedDescription)"), success: false)
            }
        }

        // Check for binary content (null bytes in first 512 bytes)
        let sampleSize = min(fileData.count, 512)
        let sample = fileData.prefix(sampleSize)
        if sample.contains(0) {
            let hexPreview = fileData.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            return FileToolResult(
                output: noted("[\(path) | \(fileData.count) bytes | binary file]\nHex preview: \(hexPreview)"),
                success: true
            )
        }

        guard let fullText = String(data: fileData, encoding: .utf8) else {
            return FileToolResult(output: noted("Error: \(path) is not valid UTF-8 text"), success: false)
        }

        let allLines = fullText.components(separatedBy: "\n")
        let totalLines = allLines.count

        // Apply offset/direction and line limit
        let selectedLines: ArraySlice<String>
        let displayStart: Int  // 1-based line number of first returned line
        let displayEnd: Int    // 1-based line number of last returned line

        if direction == "tail" {
            let lineLimit = maxLines ?? allLines.count
            let sliced = allLines.suffix(lineLimit)
            selectedLines = sliced
            displayStart = allLines.count - sliced.count + 1
            displayEnd = allLines.count
        } else {
            let startIdx = min(offset - 1, allLines.count)
            let lineLimit = maxLines ?? (allLines.count - startIdx)
            let endIdx = min(startIdx + lineLimit, allLines.count)
            selectedLines = allLines[startIdx..<endIdx]
            displayStart = startIdx + 1
            displayEnd = endIdx
        }
        var content = selectedLines.joined(separator: "\n")

        // Apply max_length truncation.
        //
        // [T-fileread-truncation-header] The header used to keep reporting the
        // line range chosen BEFORE this truncation, so a 1324-line file cut at
        // 80 000 chars still announced "showing lines 1-1324 of 1324" — the
        // agent read that as "the whole file arrived" and never paged on. The
        // `(truncated at N chars)` note contradicted the range right next to
        // it, and offered nothing actionable.
        //
        // So the truncated branch now recomputes which lines actually survived
        // and hands back the offset to resume from. Everything here is inside
        // `content.count > maxLength`; the untruncated path is byte-identical
        // to before.
        var wasTruncated = false
        var effectiveStart = displayStart
        var effectiveEnd = displayEnd
        var nextOffset: Int?
        if content.count > maxLength {
            wasTruncated = true
            if direction == "tail" {
                // tail means "the end of the file". Taking a prefix here threw
                // away the very lines that were asked for and returned the
                // start of the tail window instead.
                content = String(content.suffix(maxLength))
                // Drop a leading partial line so the first line is whole.
                if let firstNewline = content.firstIndex(of: "\n"),
                   content.distance(from: content.startIndex, to: firstNewline) < content.count - 1 {
                    content = String(content[content.index(after: firstNewline)...])
                }
                effectiveStart = displayEnd - content.components(separatedBy: "\n").count + 1
                // No next_offset for tail: paging forward from the end of the
                // file is meaningless, and inventing one would send the agent
                // somewhere it did not ask to go.
            } else {
                content = String(content.prefix(maxLength))
                // Back off to the last complete line. A half-line would either
                // be re-read whole on the next page (duplicated) or silently
                // stitched onto the next chunk (corrupted).
                if let lastNewline = content.lastIndex(of: "\n") {
                    content = String(content[content.startIndex..<lastNewline])
                }
                effectiveEnd = displayStart + content.components(separatedBy: "\n").count - 1
                if effectiveEnd < totalLines { nextOffset = effectiveEnd + 1 }
            }
        }

        let rangeInfo = "showing lines \(effectiveStart)-\(effectiveEnd) of \(totalLines)"
        var header = "[\(path) | \(fileData.count) bytes | \(totalLines) lines | \(rangeInfo)"
        if wasTruncated {
            header += " | truncated at \(maxLength) chars"
            if let nextOffset {
                // Named to match the tool's own `offset` parameter so the model
                // can copy it straight into the next call.
                header += ", next_offset=\(nextOffset)"
            } else {
                header += ", retry with a smaller lines value"
            }
        }
        header += "]"

        var output = "\(header)\n\(content)"
        if let minisURL = linuxPathToMinisURL(path), !AgentRunEnvironment.isStrictlyDevice {
            output += "\nminis_url: \(minisURL)"
        }
        return FileToolResult(output: noted(output), success: true)
    }

    /// Execute a file_write tool call via direct FileManager + meta.db update.
    func executeFileWrite(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String,
              let content = dict["content"] as? String else {
            return FileToolResult(output: "Error: Missing required 'path' and/or 'content' parameters", success: false)
        }

        #if DEBUG
        print("[FileWrite] ▶ START path=\(path) sessionId=\(self.sessionId ?? "<nil>") contentBytes=\(content.utf8.count)")
        #endif

        // [T-device-shell] Device-mode write protection: /System, /usr, /bin,
        // /Library, /Applications and the sensitive databases are refused
        // before any resolution happens, so nothing can be "creatable" there.
        if let denial = DeviceFilePolicy.writeDenialMessage(for: path) {
            return FileToolResult(output: denial, success: false)
        }

        // [T-offload-placeholder-write-guard issue #374] Refuse to write an
        // offload placeholder as file content. Offloading rewrites a historical
        // file_write's `content` to the stub, so a re-issued call carries the
        // reference instead of the body and would overwrite the real file with
        // it. The main gate is in +ConcurrentTools.swift before dispatch; this
        // is defense-in-depth for every other caller of this handler (debug
        // RPCs, sub-agent tool paths) so the check cannot be routed around.
        if let offloadRefusal = Self.offloadPlaceholderRefusal(
            field: "content", value: content, path: path
        ) {
            return offloadRefusal
        }

        // Pre-reject writes to read-only mounts using the Linux path directly.
        // This avoids the firmlink / symlink / case-sensitivity pitfalls of
        // comparing resolved host URLs, and catches the bypass regardless of
        // which branch `resolvePathForDirectRead` takes below.
        if MountedFolderCoordinator.isLinuxPathUnderReadOnlyMount(path) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        // If the target is under /var/minis/mounts/ (user-mounted external
        // folders bind-mounted by iSH), the mount table may not yet be
        // populated for this session — `performMount` only runs lazily when
        // the first shell command executes. Without this prime, `hostURL(for:)`
        // returns nil and we fall back to `resolveHostPath` which writes to
        // the fakefs data/ directory, silently diverging from the real host
        // folder. Force a mount prime here so the lookup hits the real path.
        if path.hasPrefix("/var/minis/mounts/"), let sid = self.sessionId {
            #if DEBUG
            let beforeSnap = await ISHExecutionCoordinator.shared.debugMountSnapshot()
            print("[FileWrite] ensureMounted BEFORE sid=\(sid) mountedSid=\(beforeSnap.sessionId ?? "<nil>") mountedPaths.count=\(beforeSnap.paths.count) keys=\(Array(beforeSnap.paths.keys))")
            #endif
            await ISHExecutionCoordinator.shared.ensureMounted(for: sid)
            #if DEBUG
            let afterSnap = await ISHExecutionCoordinator.shared.debugMountSnapshot()
            print("[FileWrite] ensureMounted AFTER sid=\(sid) mountedSid=\(afterSnap.sessionId ?? "<nil>") mountedPaths.count=\(afterSnap.paths.count) keys=\(Array(afterSnap.paths.keys))")
            for (k, v) in afterSnap.paths {
                print("[FileWrite]   mount[\(k)] -> \(v.path)")
            }
            #endif
        } else {
            #if DEBUG
            if path.hasPrefix("/var/minis/mounts/") {
                print("[FileWrite] ensureMounted SKIPPED path=\(path) — sessionId is nil")
            }
            #endif
        }

        // Write-specific resolution for /var/minis/mounts/ targets:
        // `resolvePathForDirectRead` gates its mount-table result on
        // `fileExists(resolved)` — fine for reads, wrong for writes because a
        // brand-new file doesn't exist yet. That gate silently falls through
        // to `resolveMinisURL` which returns a per-session fake path
        // (`minisPersistentBase/<sid>/mounts/...`) that's not inside the
        // fakefs `data/` dir, so the defense-in-depth check below also misses
        // it and the write "succeeds" to a location nobody sees.
        //
        // For writes we want the mount-table URL even when the target file
        // doesn't exist yet — the parent directory will be `mkdir -p`'d below,
        // and the file will be created at the real host path (bind-mounted
        // into iSH and visible in iOS Files).
        // [T-device-shell] `[path-remap] …` note produced by the device-aware
        // resolver (nil unless this call translated a /var/minis path).
        var remapNote: String? = nil
        let hostURL: URL?
        if path.hasPrefix("/var/minis/mounts/") {
            let mountURL = await ISHExecutionCoordinator.shared.hostURL(for: path)
            #if DEBUG
            print("[FileWrite] hostURL(for:\(path)) → \(mountURL?.path ?? "<nil>")")
            #endif
            if let mountURL {
                hostURL = mountURL
                logger.notice("📂[RESOLVE-write] \(path) → \(mountURL.path) (mount table, unconditional for writes)")
                #if DEBUG
                print("[FileWrite] using MOUNT-TABLE URL: \(mountURL.path)")
                #endif
            } else {
                hostURL = await resolvePathForDirectRead(path)
                #if DEBUG
                print("[FileWrite] mount table miss, resolvePathForDirectRead → \(hostURL?.path ?? "<nil>")")
                #endif
            }
        } else {
            // [T-device-shell] Device-aware: a real device path in device mode
            // (and in hybrid when it is inside the write allowlist), /var/minis
            // remapped to the app container (note echoed below).
            let resolution = await resolveToolWritePath(path)
            remapNote = resolution.remapNote
            hostURL = resolution.url
            #if DEBUG
            print("[FileWrite] non-mounts path, resolveToolPath → \(hostURL?.path ?? "<nil>")")
            #endif
        }

        guard let hostURL else {
            #if DEBUG
            print("[FileWrite] ✗ ABORT hostURL is nil for path=\(path)")
            #endif
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }
        #if DEBUG
        print("[FileWrite] FINAL hostURL=\(hostURL.path)")
        #endif

        // Defense-in-depth: also check after host-URL resolution in case the
        // path didn't match the Linux-prefix form but still resolved into a
        // mounted folder.
        if MountedFolderCoordinator.isUnderReadOnlyMount(hostURL) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        let appendMode = (dict["append"] as? Bool) ?? false
        let createDirs = (dict["create_dirs"] as? Bool) ?? false

        // [T-device-shell] Device mode does NOT create intermediate directories:
        // the real filesystem is not the place for a tool to invent a tree, and
        // a typo would otherwise leave half-populated paths behind. The parent
        // must already exist; the refusal names both the fix and the safe roots.
        // 1.15 moved the write (and its `mkdir -p`) into FileToolIO, so the rule
        // is enforced here — before the write is attempted — and the createDirs
        // flag is withheld from FileToolIO for device targets just below.
        let isDeviceTarget = AgentRunEnvironment.isStrictlyDevice
            && path.hasPrefix("/")
            && !(path == "/var/minis" || path.hasPrefix("/var/minis/"))
        if isDeviceTarget {
            let fm = FileManager.default
            var parentIsDirectory: ObjCBool = false
            let parentPath = hostURL.deletingLastPathComponent().path
            var parentExists = fm.fileExists(atPath: parentPath, isDirectory: &parentIsDirectory)
            // [T-jb-file-rw] Inside the device write allowlist the parent may be
            // created: on TrollStore without a jailbreak there is no shell, so
            // "mkdir -p via shell_execute" was advice the agent could not follow
            // and new folders under /var/mobile were impossible. Outside the
            // allowlist the refusal below still applies.
            if !parentExists, case .allow = DeviceFilePolicy.writeDecision(parentPath),
               (try? fm.createDirectory(atPath: parentPath, withIntermediateDirectories: true)) != nil {
                parentExists = fm.fileExists(atPath: parentPath, isDirectory: &parentIsDirectory)
            }
            guard parentExists, parentIsDirectory.boolValue else {
                return FileToolResult(
                    output: "Error: parent directory \(parentPath) does not exist (or is not a directory) in device environment mode — file_write only creates directories inside the device write allowlist. Nothing was written. "
                        + "Create it first (`mkdir -p \(parentPath)` via shell_execute), or write under \(DeviceFilePolicy.writeRootsDescription), or /var/minis (workspace/attachments/…).",
                    success: false
                )
            }
        }
        guard let contentData = content.data(using: .utf8) else {
            return FileToolResult(output: "Error: Content is not valid UTF-8", success: false)
        }

        // Defense-in-depth: if the Linux path is under /var/minis/mounts/ but
        // the resolved hostURL landed anywhere other than the real external
        // folder (the fakefs `data/var/minis/mounts/` shadow, or a per-session
        // `minisPersistentBase/<sid>/mounts/` fallback path), the mount-table
        // lookup missed and we'd be writing to an orphan file invisible to
        // both iSH and the real host folder. Reject rather than silently
        // "succeed".
        if path.hasPrefix("/var/minis/mounts/") {
            let resolvedPath = hostURL.standardizedFileURL.path
            let fakefsMountsPrefix = RootfsManager.shared.dataPath
                .appendingPathComponent("var/minis/mounts").standardizedFileURL.path
            let sessionFallbackPrefix = Self.minisPersistentBase
                .standardizedFileURL.path
            #if DEBUG
            print("[FileWrite] defenseCheck resolved=\(resolvedPath)")
            print("[FileWrite] defenseCheck fakefsMountsPrefix=\(fakefsMountsPrefix)")
            print("[FileWrite] defenseCheck sessionFallbackPrefix=\(sessionFallbackPrefix)")
            print("[FileWrite] defenseCheck hitFakefs=\(resolvedPath.hasPrefix(fakefsMountsPrefix)) hitSessionFallback=\(resolvedPath.hasPrefix(sessionFallbackPrefix))")
            #endif
            if resolvedPath.hasPrefix(fakefsMountsPrefix)
                || resolvedPath.hasPrefix(sessionFallbackPrefix) {
                #if DEBUG
                print("[FileWrite] ✗ DEFENSE REJECT path=\(path) resolved=\(resolvedPath)")
                #endif
                return FileToolResult(
                    output: "Error: mount for \(path) is not active — the file would be written to an internal location invisible to both iSH and the real folder. Ensure the folder is mounted in Settings → Mount External Folders, then retry.",
                    success: false
                )
            }
        }

        // [R19.5 FileGuard] This host-side FileManager write never enters the
        // iSH fakefs, so the syscall hook cannot see it. When the target
        // already exists (overwrite or append), ask through the same
        // FileDeletionGuard prompt and save the original bytes to Recovery
        // Trash BEFORE anything is written. A refusal or a failed recovery
        // copy returns an error result and the file is left untouched.
        if let fileGuardRefusal = await FileDeletionGuard.shared.guardHostToolWrite(
            guestPath: path, hostPath: hostURL.path, operation: .overwrite, sessionId: sessionId) {
            return FileToolResult(output: fileGuardRefusal, success: false)
        }

        // [T-filetool-io-offmain] Create the parent directory (if needed) and
        // write off the main thread with a timeout; an iCloud target is
        // written under file coordination. The directory is now created after
        // the read-only and mount checks above, not before them.
        // [T-system-write-backup] Keep the original before changing a device file.
        // [T-turn-checkpoints] …and the workspace version for /undo.
        let checkpointSid = sessionId
        let backupNote: String?
        do {
            // [R19.8 file-edit-concurrency] The backup and the write are one
            // exclusive unit for this target. Another file tool call (any
            // session, any batch) cannot write between the backup and the
            // actual overwrite/append; different files still run in parallel.
            backupNote = try await FileToolIO.run("Writing \(path)", writes: true, exclusive: true, url: hostURL) { cancellation in
                if let checkpointSid { TurnCheckpointStore.capture(hostURL, sessionId: checkpointSid) }
                let note = SystemWriteBackup.backupBeforeWrite(hostURL, tool: "file_write")
                if cancellation.isCancelled { throw CancellationError() }
                try FileToolIO.writeData(contentData, to: hostURL, append: appendMode,
                                         createDirs: createDirs && !isDeviceTarget, cancellation: cancellation)
                return note
            }
            #if DEBUG
            print("[FileWrite] \(appendMode ? "APPENDED" : "WROTE") \(contentData.count) bytes to \(hostURL.path)")
            #endif
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] write failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error writing \(path): \(ioError)", success: false)
        } catch is CancellationError {
            AppLogger(category: "FileTool").warning("[FileTool] write cancelled path=\(path)")
            throw CancellationError()
        } catch {
            #if DEBUG
            print("[FileWrite] ✗ WRITE ERROR path=\(path) url=\(hostURL.path) err=\(error.localizedDescription)")
            #endif
            return FileToolResult(output: "Error writing \(path): \(error.localizedDescription)", success: false)
        }

        // [R19.4 P6/E3] The bytes are on disk: drop cached thumbnails for the
        // resolved file so the next render decodes the new version (no TTL /
        // restart wait). `noteFileRewritten` also bumps the app-side write
        // generation folded into `minisMediaCacheKey`, which invalidates the
        // fingerprint-keyed UI even when mtime+size did not change.
        ThumbnailCache.shared.noteFileRewritten(at: hostURL.path)
        MinisMediaCache.shared.invalidateFingerprint(for: hostURL.path)

        // Ensure parent directories and file path exist in meta.db.
        // [T-device-shell] Skipped in `.device` mode: the write landed on the
        // real filesystem, and seeding meta.db with a device path would create a
        // fakefs phantom entry pointing at a data/ file that does not exist.
        if !AgentRunEnvironment.isStrictlyDevice {
            if createDirs {
                let parentLinux = (path as NSString).deletingLastPathComponent
                ensureParentDirsInMetaDB(for: parentLinux)
            }
            ensureFakefsMetadata(for: path, isDirectory: false)
        }

        let bytesWritten = contentData.count
        let action = appendMode ? "Appended" : "Wrote"
        var result = "\(action) to \(path) (\(bytesWritten) bytes)"
        if let remapNote {
            result = remapNote + "\n" + result
        }
        if let backupNote {
            result += "\n" + backupNote
        }
        // [T-workspace-hooks]
        if let hookNote = await WorkspaceHooks.postEditNote(path: path, sessionId: sessionId) {
            result += "\n" + hookNote
        }
        if let minisURL = linuxPathToMinisURL(path), !AgentRunEnvironment.isStrictlyDevice {
            result += "\nminis_url: \(minisURL)"
        }
        return FileToolResult(output: result, success: true)
    }

    func executeFileEdit(from json: String) async throws -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String,
              let oldString = dict["old_string"] as? String,
              let newString = dict["new_string"] as? String else {
            return FileToolResult(output: "Error: Missing required parameters (path, old_string, new_string)", success: false)
        }

        // [T-offload-placeholder-write-guard issue #374] See executeFileWrite.
        // Only the REPLACEMENT text is checked: a placeholder in `old_string` is
        // just a search that will not match, which is reported normally below.
        if let offloadRefusal = Self.offloadPlaceholderRefusal(
            field: "new_string", value: newString, path: path
        ) {
            return offloadRefusal
        }

        // [T-device-shell] Same device-mode write protection as file_write.
        if let denial = DeviceFilePolicy.writeDenialMessage(for: path) {
            return FileToolResult(output: denial, success: false)
        }

        // Pre-reject edits to read-only mounts via Linux path first — immune
        // to firmlink / case-sensitivity issues that can hide mount membership.
        if MountedFolderCoordinator.isLinuxPathUnderReadOnlyMount(path) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        // [T-device-shell] Device-aware resolution (real device path, or the
        // /var/minis → app-container remap reported as [path-remap]).
        let editResolution = await resolveToolWritePath(path)
        let editRemapNote = editResolution.remapNote
        guard let hostURL = editResolution.url else {
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }

        // [T-device-shell] file_edit only touches regular UTF-8 text files.
        // A directory or a binary file is refused with the reason and a next
        // step, instead of failing later inside the string decoder.
        var editIsDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: hostURL.path, isDirectory: &editIsDirectory),
           editIsDirectory.boolValue {
            return FileToolResult(
                output: "Error: \(path) is a directory — file_edit only edits text files. "
                    + "Use file_read to list it, then edit one of the files inside.",
                success: false
            )
        }
        if let probeHandle = try? FileHandle(forReadingFrom: hostURL) {
            let probe = try? probeHandle.read(upToCount: 512)
            try? probeHandle.close()
            if let probe, probe.contains(0) {
                return FileToolResult(
                    output: "Error: \(path) looks like a binary file — file_edit only edits UTF-8 text. "
                        + "Use file_read for a hex preview, or change the bytes with shell_execute.",
                    success: false
                )
            }
        }

        // Defense-in-depth after host-URL resolution.
        if MountedFolderCoordinator.isUnderReadOnlyMount(hostURL) {
            return FileToolResult(
                output: "Error: \(path) is inside a read-only mounted folder and cannot be modified. Toggle writability in Settings → Mount External Folders if this is a mistake.",
                success: false
            )
        }

        guard FileManager.default.fileExists(atPath: hostURL.path) else {
            return FileToolResult(output: "Error: File does not exist: \(path). Use file_write to create new files.", success: false)
        }

        guard !oldString.isEmpty else {
            return FileToolResult(output: "Error: old_string must not be empty. Use file_write to create or overwrite files.", success: false)
        }

        let replaceAll = (dict["replace_all"] as? Bool) ?? false

        // [R19.6 FileGuard] Match BEFORE asking the user or saving a recovery
        // copy: an old_string that is not found, or is ambiguous without
        // replace_all, must fail right here — no confirmation dialog and no
        // Recovery Trash entry for an edit that cannot apply. The pre-flight
        // uses the same matcher/coordination as FileToolIO.editFile, off the
        // main thread and with the same timeout.
        do {
            let preflightFailure: String? = try await FileToolIO.run("Checking \(path)", exclusive: true, url: hostURL) { cancellation in
                try FileToolIO.preflightEdit(hostURL, path: path, oldString: oldString, newString: newString,
                                             replaceAll: replaceAll, cancellation: cancellation)
            }
            if let preflightFailure {
                return FileToolResult(output: preflightFailure, success: false)
            }
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] edit preflight failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error editing \(path): \(ioError)", success: false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return FileToolResult(output: "Error editing \(path): \(error.localizedDescription)", success: false)
        }

        // [R19.5 FileGuard] file_edit rewrites an existing file through
        // FileManager (outside fakefs). Confirm + save the pre-edit bytes to
        // Recovery Trash first; a refusal returns here and nothing is edited.
        if let fileGuardRefusal = await FileDeletionGuard.shared.guardHostToolWrite(
            guestPath: path, hostPath: hostURL.path, operation: .overwrite, sessionId: sessionId) {
            return FileToolResult(output: fileGuardRefusal, success: false)
        }

        // [T-filetool-io-offmain] Read, match/replace and write back off the
        // main thread, with a timeout. An iCloud file is downloaded first and
        // edited under one coordinated read+write. This String(contentsOf:)
        // used to run on the main actor: on 2026-10-02 an edit of a mounted
        // Surge iCloud config blocked in read() for 75s and FrontBoard's
        // watchdog killed the app, twice. The matching code itself moved
        // unchanged into FileToolIO.applyEdit.
        // [T-system-write-backup] Keep the original before changing a device file.
        let editCheckpointSid = sessionId
        let editRun: (backupNote: String?, outcome: FileToolIO.EditOutcome)
        do {
            // [R19.8 file-edit-concurrency] One worker owns the target from
            // the backup through the final read-match-write. The actual edit
            // re-reads the latest bytes inside that lease; it never writes
            // back a copy read before another same-file edit committed.
            editRun = try await FileToolIO.run("Editing \(path)", writes: true, exclusive: true, url: hostURL) { cancellation in
                if let editCheckpointSid { TurnCheckpointStore.capture(hostURL, sessionId: editCheckpointSid) }
                let backupNote = SystemWriteBackup.backupBeforeWrite(hostURL, tool: "file_edit")
                if cancellation.isCancelled { throw CancellationError() }
                let outcome = try FileToolIO.editFile(hostURL, path: path, oldString: oldString, newString: newString,
                                                      replaceAll: replaceAll, cancellation: cancellation)
                return (backupNote, outcome)
            }
        } catch let ioError as FileToolIO.IOError {
            AppLogger(category: "FileTool").warning("[FileTool] edit failed path=\(path): \(ioError)")
            return FileToolResult(output: "Error editing \(path): \(ioError)", success: false)
        } catch is CancellationError {
            AppLogger(category: "FileTool").warning("[FileTool] edit cancelled path=\(path)")
            throw CancellationError()
        } catch {
            return FileToolResult(output: "Error editing \(path): \(error.localizedDescription)", success: false)
        }
        let editBackupNote = editRun.backupNote
        let outcome = editRun.outcome
        guard case let .edited(replacementCount, bytes, fuzzyNote) = outcome else {
            if case let .failed(message) = outcome {
                return FileToolResult(output: message, success: false)
            }
            return FileToolResult(output: "Error editing \(path)", success: false)
        }

        // [R19.4 P6/E3] Same invalidation as file_write once the edit landed.
        ThumbnailCache.shared.noteFileRewritten(at: hostURL.path)
        MinisMediaCache.shared.invalidateFingerprint(for: hostURL.path)

        // [T-device-shell] No fakefs bookkeeping for a real device path.
        if !AgentRunEnvironment.isStrictlyDevice {
            ensureFakefsMetadata(for: path, isDirectory: false)
        }

        let replacements = replacementCount == 1 ? "1 replacement" : "\(replacementCount) replacements"
        var result = "Edited \(path) (\(replacements), \(bytes) bytes)"
        if let note = fuzzyNote {
            result += " — \(note)"
        }
        if let minisURL = linuxPathToMinisURL(path), !AgentRunEnvironment.isStrictlyDevice {
            result += "\nminis_url: \(minisURL)"
        }
        if let editRemapNote {
            result = editRemapNote + "\n" + result
        }
        if let editBackupNote {
            result += "\n" + editBackupNote
        }
        if let hookNote = await WorkspaceHooks.postEditNote(path: path, sessionId: sessionId) {
            result += "\n" + hookNote
        }
        return FileToolResult(output: result, success: true)
    }

}

// MARK: - [T-device-shell] Device filesystem policy

/// Path policy for the device environment. Deliberately a *default-deny*
/// allowlist on both sides: in device mode the filesystem is the real iOS
/// volume, so "the model asked for it" is not a good enough reason to read
/// the keychain or to write into /System.
///
/// Three layers, in this order:
///   1. canonicalise (realpath) — a symlink cannot smuggle a path past the
///      checks, and a not-yet-existing write target is canonicalised through
///      its deepest existing ancestor;
///   2. sensitive roots (keychain / accounts / sms / address book / photo DB /
///      system databases) are refused for read AND write;
///   3. the allowlist — read roots, and the narrower write roots, minus the
///      read-only system trees below.
///
/// Everything is a no-op in `.app` mode: App Store builds and existing installs
/// keep the iSH fakefs semantics they have always had.
enum DeviceFilePolicy {

    enum Decision {
        case allow(URL)
        case deny(String)
    }

    /// Directories the agent may READ in device mode.
    static let readRoots = [
        "/private/var/mobile", "/var/mobile",
        "/private/var/containers", "/var/containers",
        "/private/var/tmp", "/var/tmp", "/tmp", "/private/tmp",
        "/private/var/log", "/var/log",
        "/private/var/jb", "/var/jb",
        "/private/etc", "/etc",
        "/private/var/root", "/var/root",
        "/usr", "/bin", "/sbin", "/Library", "/Applications", "/System",
    ]

    /// [T-jb-roots] `readRoots` plus the jailbreak root as `realpath` reports
    /// it. Every path is canonicalised before matching, and rootless /var/jb
    /// (and roothide's /.jbroot-<hash>) resolve to /private/preboot/<hash>/…,
    /// which no static root covered — so every /var/jb read was refused as
    /// "outside the device read allowlist".
    static var readRootsEffective: [String] {
        readRoots + jailbreakResolvedRoots
    }

    /// The jailbreak prefixes after symlink resolution (empty on stock iOS).
    static var jailbreakResolvedRoots: [String] {
        var roots: [String] = []
        for prefix in DeviceShellExecutor.jailbreakPrefixes {
            if let resolved = DeviceEnvironmentInfo.resolvedPath(prefix), !roots.contains(resolved) {
                roots.append(resolved)
            }
        }
        return roots
    }

    /// [T-jb-file-rw] The jailbreak's own user-writable trees. They sit under
    /// /private/preboot once resolved, so `writeDecision` lets them through
    /// ahead of `writeDeniedRoots`.
    static var jailbreakWritableRoots: [String] {
        jailbreakResolvedRoots.flatMap { [$0 + "/var/mobile", $0 + "/tmp", $0 + "/var/tmp"] }
    }

    /// Directories the agent may WRITE in device mode.
    ///
    /// [T-jb-file-rw] Widened from Documents / Library/Minis / tmp to the whole
    /// mobile home: on a TrollStore or jailbroken install "system file access"
    /// is expected to be read & write, and every device write already goes
    /// through the System File Writes permission (ask every time by default).
    /// `sensitiveRoots` (keychains, accounts, SMS, photo database, …) stay
    /// refused, and system trees stay read-only for the file tools.
    static let writeRoots = [
        "/private/var/mobile", "/var/mobile",
        "/private/var/tmp", "/var/tmp", "/tmp", "/private/tmp",
    ]

    /// `writeRoots` plus THIS app's own container. NSHomeDirectory() is only
    /// added when it is a real container: a platform-application build can run
    /// with HOME=/var/mobile, and whitelisting that would whitelist everything.
    static var writeRootsEffective: [String] {
        var roots = writeRoots
        roots += jailbreakWritableRoots
        let home = DeviceEnvironmentInfo.resolvedPath(NSHomeDirectory()) ?? NSHomeDirectory()
        if home != "/", home != "/var/mobile", home != "/private/var/mobile",
           !matches(home, roots) {
            roots.append(home)
        }
        return roots
    }

    /// Human-readable list for refusal messages.
    static var writeRootsDescription: String {
        "anywhere on the device except the keychain databases (the sealed system volume "
            + "stays read-only at the OS level)"
    }

    /// Read-only system trees. Also covered by `writeRoots` being narrow, but
    /// listed explicitly so the refusal names the real reason.
    static let writeDeniedRoots = [
        "/System", "/usr", "/bin", "/sbin", "/Library", "/Applications",
        "/private/preboot", "/private/var/jb", "/var/jb",
        "/var/jb/usr", "/var/jb/bin", "/var/jb/sbin", "/var/jb/Library", "/var/jb/Applications",
    ]

    /// Refused for read AND write. [T-device-full-access] Only the keychain
    /// databases stay off limits: device mode is an explicit opt-in on a
    /// jailbreak / TrollStore install, and the user expects the whole
    /// filesystem to be reachable once it is on. Writes still go through the
    /// System File Writes permission, and the OS itself refuses writes to the
    /// sealed system volume (EROFS), which the tools report verbatim.
    static let sensitiveRoots = [
        "/private/var/Keychains", "/var/Keychains",
        "/private/var/mobile/Library/Keychains", "/var/mobile/Library/Keychains",
    ]

    // MARK: Decisions

    static func readDecision(_ path: String) -> Decision {
        guard let canonical = canonicalPath(path) else {
            return .deny("the path is not an absolute device path")
        }
        if matches(canonical, sensitiveRoots) {
            return .deny("\(canonical) holds credentials or private user databases")
        }
        // [T-device-full-access] No read allowlist: every path except the
        // keychains is readable. What the process may really open is decided
        // by its sandbox profile, and a refusal there comes back as EPERM.
        return .allow(URL(fileURLWithPath: canonical))
    }

    static func writeDecision(_ path: String) -> Decision {
        guard let canonical = canonicalPath(path) else {
            return .deny("the path is not an absolute device path")
        }
        if matches(canonical, sensitiveRoots) {
            return .deny("\(canonical) holds credentials or private user databases")
        }
        // [T-device-full-access] No write allowlist either (see sensitiveRoots).
        return .allow(URL(fileURLWithPath: canonical))
    }

    // MARK: App-namespace remap + tool-specific failures

    /// `/var/minis/...` does not exist on the real device, but the app's own
    /// storage does. In device mode the file tools translate the seven
    /// namespaces to their real container locations and say so, so the model
    /// (and the transcript) can see that the path it asked for was rewritten.
    static func remapNote(path: String, resolved: URL?) -> String? {
        guard AgentRunEnvironment.isStrictlyDevice else { return nil }
        guard path == "/var/minis" || path.hasPrefix("/var/minis/") else { return nil }
        guard let resolved, resolved.path != path else { return nil }
        return "[path-remap] \(path) → \(resolved.path)"
    }

    /// read_image gets its bytes through the same resolver, but its failure
    /// branch is one generic sentence. This turns a device-mode miss into an
    /// actionable message instead (denied directory / missing file / not an
    /// image) so the model does not retry blindly or claim a false success.
    static func imageReadFailureMessage(path: String) -> String? {
        guard isDeviceCandidate(path, strict: true) else { return nil }
        if case .deny(let reason) = readDecision(path) {
            return "Error: read_image cannot read \(path) in device environment mode — \(reason). "
                + "Copy it somewhere allowed (e.g. `cp \(path) /tmp/`) and read the copy, "
                + "or switch Runtime Environment to App 环境."
        }
        let canonical = canonicalPath(path) ?? path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory) else {
            return "Error: read_image found no file at \(path) on the device "
                + "(\(canonical) does not exist). Check the path with file_read, or list the "
                + "directory first."
        }
        if isDirectory.boolValue {
            return "Error: read_image was given a directory (\(canonical)). Use file_read to "
                + "list it, then read one of the image files inside."
        }
        let attributes: [FileAttributeKey: Any] =
            (try? FileManager.default.attributesOfItem(atPath: canonical)) ?? [:]
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return "Error: \(path) exists on the device (\(size) bytes) but could not be decoded as an "
            + "image — it is not a supported format, or the read was denied by the sandbox. "
            + "Try copying it into /var/minis/attachments with shell_execute and reading that copy."
    }

    /// Non-nil only when device mode is active and the path is refused — the
    /// strings are returned to the model verbatim, with both the reason and a
    /// degradation path (requirement: never a silent fallback).
    static func readDenialMessage(for path: String) -> String? {
        // Strict device mode only: hybrid may still read the same path through
        // the app environment (and says so with `[fallback: app]`).
        guard isDeviceCandidate(path, strict: true) else { return nil }
        guard case .deny(let reason) = readDecision(path) else { return nil }
        return "Error: \(path) cannot be read in device environment mode — \(reason). "
            + "Nothing was returned. Options: switch Settings → Tools → Runtime Environment to "
            + "App 环境 and read it inside iSH, or copy it somewhere allowed with "
            + "shell_execute (e.g. `cp \(path) /tmp/`) and read the copy."
    }

    static func writeDenialMessage(for path: String) -> String? {
        guard isDeviceCandidate(path) else { return nil }
        guard case .deny(let reason) = writeDecision(path) else { return nil }
        return "Error: \(path) cannot be written in device environment mode — \(reason). "
            + "Nothing was changed on disk. Device writes are limited to "
            + "\(writeRootsDescription); /var/minis (workspace, attachments, shared, …) "
            + "stays writable through the app's own storage."
    }

    /// Device mode is only consulted for absolute paths outside /var/minis:
    /// /var/minis keeps its own namespace semantics in every mode.
    /// `strict: true` = pure `.device` mode only (hybrid is allowed to fall back
    /// to the app environment, so it must not be refused here).
    private static func isDeviceCandidate(_ path: String, strict: Bool = false) -> Bool {
        guard strict ? AgentRunEnvironment.isStrictlyDevice : AgentRunEnvironment.usesDeviceShell else { return false }
        guard path.hasPrefix("/") else { return false }
        if path == "/var/minis" || path.hasPrefix("/var/minis/") { return false }
        return true
    }

    // MARK: Canonicalisation

    /// realpath for existing paths; for a not-yet-created write target, the
    /// deepest existing ancestor is resolved and the remaining components are
    /// re-appended. Returns nil for relative paths and for any path containing
    /// "..", which is refused before realpath gets to normalise it away.
    static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\u{0}") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") { return nil }

        if let resolved = DeviceEnvironmentInfo.resolvedPath(path) { return resolved }

        var tail: [String] = [(path as NSString).lastPathComponent]
        var ancestor = (path as NSString).deletingLastPathComponent
        var depth = 0
        while !ancestor.isEmpty, ancestor != "/", depth < 32 {
            if let resolvedAncestor = DeviceEnvironmentInfo.resolvedPath(ancestor) {
                let joined = ([resolvedAncestor] + tail.reversed()).joined(separator: "/")
                return joined.replacingOccurrences(of: "//", with: "/")
            }
            tail.append((ancestor as NSString).lastPathComponent)
            ancestor = (ancestor as NSString).deletingLastPathComponent
            depth += 1
        }
        return path
    }

    /// Component-wise prefix match, so "/var/mobile2" is not treated as being
    /// under "/var/mobile".
    static func matches(_ path: String, _ roots: [String]) -> Bool {
        for root in roots {
            if path == root { return true }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(prefix) { return true }
        }
        return false
    }
}

// MARK: - [T-system-write-backup] Safety net for agent writes to the real device
//
// Before file_write / file_edit change a device file outside the app's own
// storage, the original is copied (with its permissions) into
// /var/minis/backups/system/<entry-id>/<absolute path> and one line is
// appended to journal.jsonl. Settings › Tools › System Changes lists the
// entries and restores any of them; the model sees the same directory from
// Linux. A file that did not exist yet is journalled too, so "restore" for it
// means removing the file again. Plain copies, no git: system files carry
// owners and modes git does not keep, and the net must work before any Linux
// package is installed.

struct SystemWriteBackupEntry: Codable, Identifiable, Equatable {
    let id: String
    let date: Date
    /// The device path that was about to be written.
    let path: String
    /// Copy of the original, nil when the file did not exist before.
    let backupPath: String?
    let size: Int64
    let mode: UInt16
    let tool: String
}

enum SystemWriteBackup {
    /// Files larger than this are written without a copy (and the tool output says so).
    static let maxBackupBytes: Int64 = 64 << 20
    /// Oldest entries are pruned beyond this many.
    static let maxEntries = 500

    private static let lock = NSLock()

    static var root: URL {
        RootfsManager.shared.dataPath.appendingPathComponent("var/minis/backups/system", isDirectory: true)
    }

    private static var journalURL: URL { root.appendingPathComponent("journal.jsonl") }

    /// True for a device path the net covers: device / hybrid mode, and not
    /// the app's own container or the Linux rootfs (those have their own
    /// lifecycle and would only fill the backup with app data).
    static func covers(_ url: URL, anyMode: Bool = false) -> Bool {
        // The file browser's own device-root actions are backed up whatever
        // the agent's runtime environment is.
        guard anyMode || AgentRunEnvironment.usesDeviceShell else { return false }
        let path = url.standardizedFileURL.path
        let container = (DeviceEnvironmentInfo.resolvedPath(NSHomeDirectory()) ?? NSHomeDirectory())
        let rootfs = RootfsManager.shared.rootfsPath.standardizedFileURL.path
        for excluded in [container, NSHomeDirectory(), rootfs] where !excluded.isEmpty {
            if path == excluded || path.hasPrefix(excluded + "/") { return false }
        }
        return true
    }

    /// Copies the current state of `url` before a write. Returns the line to
    /// show in the tool output, or nil when the path is not covered.
    /// Blocking file I/O — call it off the main thread.
    static func backupBeforeWrite(_ url: URL, tool: String) -> String? {
        guard covers(url, anyMode: tool == "file_browser") else { return nil }
        let fm = FileManager.default
        let path = url.standardizedFileURL.path
        let id = Self.entryId()
        var attributes: [FileAttributeKey: Any] = [:]
        var isDirectory: ObjCBool = false
        let existed = fm.fileExists(atPath: path, isDirectory: &isDirectory)
        if existed {
            guard !isDirectory.boolValue else { return nil }
            attributes = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644

        var backupPath: String?
        if existed {
            guard size <= maxBackupBytes else {
                return "[backup] skipped: \(path) is larger than \(maxBackupBytes >> 20) MB, so no copy was kept."
            }
            let destination = root.appendingPathComponent(id + path)
            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(atPath: path, toPath: destination.path)
                backupPath = destination.path
            } catch {
                return "[backup] failed (\(error.localizedDescription)) — \(path) is being changed WITHOUT a saved copy."
            }
        }

        let entry = SystemWriteBackupEntry(id: id, date: Date(), path: path, backupPath: backupPath,
                                           size: size, mode: mode, tool: tool)
        append(entry)
        if let backupPath {
            return "[backup] original saved as /var/minis/backups/system/\(id)\(path) — restore it from Settings › Tools › System Changes."
        }
        return "[backup] \(path) is new; Settings › Tools › System Changes can remove it again."
    }

    // MARK: Journal

    static func entries() -> [SystemWriteBackupEntry] {
        lock.lock(); defer { lock.unlock() }
        guard let text = try? String(contentsOf: journalURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap {
            try? decoder.decode(SystemWriteBackupEntry.self, from: Data($0.utf8))
        }.reversed()
    }

    private static func append(_ entry: SystemWriteBackupEntry) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entry) else { return }
        var lines = (try? String(contentsOf: journalURL, encoding: .utf8))?
            .split(separator: "\n").map(String.init) ?? []
        lines.append(String(decoding: data, as: UTF8.self))
        if lines.count > maxEntries {
            let dropped = lines.prefix(lines.count - maxEntries)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            for line in dropped {
                if let old = try? decoder.decode(SystemWriteBackupEntry.self, from: Data(line.utf8)) {
                    try? fm.removeItem(at: root.appendingPathComponent(old.id))
                }
            }
            lines.removeFirst(lines.count - maxEntries)
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: journalURL, atomically: true, encoding: .utf8)
    }

    // MARK: Restore

    /// Puts the device file back as it was before `entry`'s write (or removes
    /// it when it did not exist). Returns an error message, nil on success.
    static func restore(_ entry: SystemWriteBackupEntry) -> String? {
        let fm = FileManager.default
        do {
            if let backupPath = entry.backupPath {
                guard fm.fileExists(atPath: backupPath) else {
                    return AppLocalized("The saved copy is no longer there.")
                }
                let temp = entry.path + ".minis-restore"
                try? fm.removeItem(atPath: temp)
                try fm.copyItem(atPath: backupPath, toPath: temp)
                if fm.fileExists(atPath: entry.path) {
                    _ = try fm.replaceItemAt(URL(fileURLWithPath: entry.path), withItemAt: URL(fileURLWithPath: temp))
                } else {
                    try fm.moveItem(atPath: temp, toPath: entry.path)
                }
                try? fm.setAttributes([.posixPermissions: NSNumber(value: entry.mode)], ofItemAtPath: entry.path)
            } else if fm.fileExists(atPath: entry.path) {
                try fm.removeItem(atPath: entry.path)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func entryId() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(6)
    }
}

// MARK: - [T-turn-checkpoints] Undo the files a turn changed in the workspace
//
// The first time a turn's file_write / file_edit touches a file under this
// conversation's /var/minis/workspace, the file as it was (or the fact that
// it did not exist) is saved under <session>/checkpoints/<turn>/. `/undo`
// puts the newest turn's files back and drops that checkpoint, so repeated
// /undo walks back one turn at a time. Shell commands are not captured.

enum TurnCheckpointStore {
    static let maxTurns = 20

    private struct Manifest: Codable {
        var entries: [Entry]
        struct Entry: Codable {
            let path: String      // relative to the workspace
            let existed: Bool
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var currentTurn: [String: String] = [:]

    private static func checkpointsDir(for sid: String) -> URL {
        AIChatViewModel.minisWorkspacePersistentDir(for: sid)
            .deletingLastPathComponent()
            .appendingPathComponent("checkpoints", isDirectory: true)
    }

    private static func newTurnId() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: Date())
    }

    /// Called when the user sends a message: later captures go to a new turn.
    static func beginTurn(sessionId: String) {
        lock.lock(); defer { lock.unlock() }
        currentTurn[sessionId] = newTurnId()
    }

    /// Saves `url` once per turn when it lies inside the session workspace.
    /// Blocking file I/O — call off the main thread.
    static func capture(_ url: URL, sessionId: String) {
        let fm = FileManager.default
        let workspace = AIChatViewModel.minisWorkspacePersistentDir(for: sessionId)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard target.hasPrefix(workspace + "/") else { return }
        let relative = String(target.dropFirst(workspace.count + 1))

        lock.lock(); defer { lock.unlock() }
        let turn: String
        if let existing = currentTurn[sessionId] {
            turn = existing
        } else {
            turn = newTurnId()
            currentTurn[sessionId] = turn
        }
        let turnDir = checkpointsDir(for: sessionId).appendingPathComponent(turn, isDirectory: true)
        let manifestURL = turnDir.appendingPathComponent("manifest.json")
        var manifest = (try? Data(contentsOf: manifestURL))
            .flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) } ?? Manifest(entries: [])
        guard !manifest.entries.contains(where: { $0.path == relative }) else { return }

        var isDirectory: ObjCBool = false
        let existed = fm.fileExists(atPath: target, isDirectory: &isDirectory)
        if existed {
            guard !isDirectory.boolValue else { return }
            let copy = turnDir.appendingPathComponent("files", isDirectory: true).appendingPathComponent(relative)
            do {
                try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: copy)
                try fm.copyItem(atPath: target, toPath: copy.path)
            } catch {
                return
            }
        }
        manifest.entries.append(.init(path: relative, existed: existed))
        try? fm.createDirectory(at: turnDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
        }
        prune(sessionId: sessionId)
    }

    private static func turns(sessionId: String) -> [URL] {
        let dir = checkpointsDir(for: sessionId)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().map { dir.appendingPathComponent($0, isDirectory: true) }
    }

    private static func prune(sessionId: String) {
        let all = turns(sessionId: sessionId)
        guard all.count > maxTurns else { return }
        for old in all.prefix(all.count - maxTurns) {
            try? FileManager.default.removeItem(at: old)
        }
    }

    /// Restores the newest turn's workspace files. Returns the restored
    /// relative paths, or nil when there is nothing to undo.
    static func undoLatest(sessionId: String) -> (restored: [String], failed: [String])? {
        lock.lock(); defer { lock.unlock() }
        guard let latest = turns(sessionId: sessionId).last else { return nil }
        let fm = FileManager.default
        let workspace = AIChatViewModel.minisWorkspacePersistentDir(for: sessionId)
        guard let data = try? Data(contentsOf: latest.appendingPathComponent("manifest.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            try? fm.removeItem(at: latest)
            return nil
        }
        var restored: [String] = []
        var failed: [String] = []
        for entry in manifest.entries {
            let destination = workspace.appendingPathComponent(entry.path)
            do {
                if entry.existed {
                    let copy = latest.appendingPathComponent("files", isDirectory: true).appendingPathComponent(entry.path)
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                    try fm.copyItem(at: copy, to: destination)
                } else if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                restored.append(entry.path)
            } catch {
                failed.append(entry.path)
            }
        }
        try? fm.removeItem(at: latest)
        // The next write starts a fresh turn rather than refilling this one.
        currentTurn[sessionId] = nil
        return (restored, failed)
    }
}

// MARK: - [T-search-files] Native code search

/// `search_files`: regex search over a directory tree, run natively on the
/// host (not inside the emulated Linux), so large trees are searched at
/// device speed. Paths in the output are given back in the form the model
/// asked for (the Linux or device path it passed in).
enum FileSearch {
    static let toolName = "search_files"
    static let maxMatches = 200
    static let maxFileBytes = 2 << 20
    static let skippedDirectories: Set<String> = [".git", "node_modules", ".build", "DerivedData", "Pods", "__pycache__", ".venv"]

    struct Match { let path: String; let line: Int; let text: String }

    /// Blocking — run it through FileToolIO.run.
    static func search(root: URL, displayRoot: String, pattern: NSRegularExpression,
                       glob: String?, cancellation: FileToolIO.Cancellation) -> (matches: [Match], scanned: Int, truncated: Bool) {
        let fm = FileManager.default
        var matches: [Match] = []
        var scanned = 0
        let rootPath = root.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: rootPath, isDirectory: &isDirectory) else { return ([], 0, false) }
        let files: [URL]
        if isDirectory.boolValue {
            guard let enumerator = fm.enumerator(at: URL(fileURLWithPath: rootPath),
                                                 includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isDirectoryKey],
                                                 options: [], errorHandler: { _, _ in true }) else { return ([], 0, false) }
            var collected: [URL] = []
            for case let url as URL in enumerator {
                if cancellation.isCancelled { break }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    if skippedDirectories.contains(url.lastPathComponent) { enumerator.skipDescendants() }
                    continue
                }
                guard values?.isRegularFile == true, (values?.fileSize ?? 0) <= maxFileBytes else { continue }
                if let glob, !matchesGlob(url.lastPathComponent, glob) { continue }
                collected.append(url)
                if collected.count >= 20_000 { break }
            }
            files = collected
        } else {
            files = [URL(fileURLWithPath: rootPath)]
        }
        for file in files {
            if cancellation.isCancelled || matches.count >= maxMatches { break }
            guard let data = try? Data(contentsOf: file), !data.prefix(4096).contains(0) else { continue }
            scanned += 1
            let text = String(decoding: data, as: UTF8.self)
            var lineNumber = 0
            text.enumerateLines { line, stop in
                lineNumber += 1
                let range = NSRange(line.startIndex..., in: line)
                if pattern.firstMatch(in: line, range: range) != nil {
                    let relative = file.path.hasPrefix(rootPath) ? String(file.path.dropFirst(rootPath.count)) : file.path
                    let shown = isDirectory.boolValue
                        ? (displayRoot.hasSuffix("/") ? String(displayRoot.dropLast()) : displayRoot) + relative
                        : displayRoot
                    matches.append(Match(path: shown, line: lineNumber, text: String(line.prefix(240))))
                    if matches.count >= maxMatches { stop = true }
                }
            }
        }
        return (matches, scanned, matches.count >= maxMatches)
    }

    /// `*.swift`, `*.{js,ts}`-free simple globs: `*` and `?` only.
    static func matchesGlob(_ name: String, _ glob: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: glob)
            .replacingOccurrences(of: "\\*", with: ".*")
            .replacingOccurrences(of: "\\?", with: ".")
        return name.range(of: "^" + escaped + "$", options: [.regularExpression, .caseInsensitive]) != nil
    }
}

extension AIChatViewModel {
    func executeSearchFiles(from json: String) async -> FileToolResult {
        guard let data = json.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let patternText = dict["pattern"] as? String, !patternText.isEmpty else {
            return FileToolResult(output: "Error: Missing required parameter 'pattern'.", success: false)
        }
        let path = (dict["path"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "/var/minis/workspace"
        let glob = (dict["glob"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let ignoreCase = (dict["ignore_case"] as? Bool) ?? false
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: patternText, options: ignoreCase ? [.caseInsensitive] : [])
        } catch {
            return FileToolResult(output: "Error: invalid regular expression: \(error.localizedDescription)", success: false)
        }
        let resolution = await resolveToolPath(path)
        guard let root = resolution.url else {
            return FileToolResult(output: "Error: Invalid path: \(path)", success: false)
        }
        do {
            let outcome = try await FileToolIO.run("Searching \(path)", timeout: 60, url: root) { cancellation in
                FileSearch.search(root: root, displayRoot: path, pattern: regex, glob: glob, cancellation: cancellation)
            }
            guard !outcome.matches.isEmpty else {
                return FileToolResult(output: "No matches for /\(patternText)/ in \(path) (\(outcome.scanned) text files searched).",
                                      success: true)
            }
            var lines = outcome.matches.map { "\($0.path):\($0.line): \($0.text)" }
            if outcome.truncated {
                lines.append("[stopped at \(FileSearch.maxMatches) matches — narrow the pattern, path or glob]")
            }
            return FileToolResult(output: lines.joined(separator: "\n"), success: true)
        } catch {
            return FileToolResult(output: "Error searching \(path): \(error)", success: false)
        }
    }
}

// MARK: - [T-workspace-hooks] User scripts run at fixed points of a turn
//
// /var/minis/workspace/.minis/hooks/post_edit  — after every successful
//     file_write / file_edit inside the workspace, with the edited path as $1;
//     its output is appended to the tool result, so the model sees lint/test
//     failures right away.
// /var/minis/workspace/.minis/hooks/turn_end   — after the agent finishes a
//     turn; non-empty output or a failure is shown in the chat.
// Both run in the Linux environment with `sh`, from the workspace directory.

enum WorkspaceHooks {
    static let outputLimit = 2000

    static func exists(_ name: String, sessionId: String) -> Bool {
        let url = AIChatViewModel.minisWorkspacePersistentDir(for: sessionId)
            .appendingPathComponent(".minis/hooks/\(name)")
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func run(_ name: String, args: [String], sessionId: String,
                    timeout: TimeInterval = 60) async -> (output: String, exitCode: Int)? {
        guard exists(name, sessionId: sessionId), ISHKernel.shared.isBooted else { return nil }
        let command = "cd /var/minis/workspace && sh .minis/hooks/\(name)"
            + args.map { " " + DeviceShellExecutor.shellQuote($0) }.joined()
        do {
            let result = try await ISHExecutionCoordinator.shared.execute(
                sessionId: sessionId, command: command, timeout: timeout,
                lineCallback: { _ in }, partialCallback: { _ in }, pidCallback: { _ in })
            var output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if output == "(command completed with no output)" { output = "" }
            if output.count > outputLimit { output = String(output.prefix(outputLimit)) + "\n…" }
            return (output, result.exitCode)
        } catch {
            return (error.localizedDescription, -1)
        }
    }

    /// The text appended to a file tool's result, nil when no hook ran.
    static func postEditNote(path: String, sessionId: String?) async -> String? {
        guard let sessionId,
              path == "/var/minis/workspace" || path.hasPrefix("/var/minis/workspace/"),
              !path.contains("/.minis/hooks/"),
              let outcome = await run("post_edit", args: [path], sessionId: sessionId) else { return nil }
        return "[hook post_edit exit \(outcome.exitCode)]" + (outcome.output.isEmpty ? "" : "\n" + outcome.output)
    }
}
