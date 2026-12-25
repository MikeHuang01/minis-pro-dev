//
//  FileGuardCore.swift
//  MinisApp
//
//  [FEAT-minis-fileguard] Settings › Storage › File Deletion Protection.
//
//  The PURE decision table for the delete guard: which folders are protected,
//  where a path lies, what is never worth asking about, and the exact note
//  appended to a command's output when a delete is refused. No UIKit, no
//  shared state, no file-system access beyond the injected canonicaliser — so
//  the whole table is testable as shipped (MinisTests/Standalone/
//  FileGuardCoreTests.swift compiles THIS file by itself).
//
//  The runtimes that act on it:
//    * FileDeletionGuard.swift  — the settings store, the C-hook evaluation,
//                                 the blocking wait, the audit log.
//    * FileGuardPromptPresenter.swift — the on-screen confirmation.
//    * FileGuardBridge.{h,m}     — the C ↔ Swift trampoline installed into iSH.
//
//  Spec (Minis Bot, concepts/file-protection.md): in protected folders the app
//  asks before a shell command deletes a file, deletes a directory, or replaces
//  one file by renaming another over it — the same from any program (Python,
//  git, a script), because enforcement is in the iSH file-system layer, not in
//  a command parser.
//
//  [R19.4] In-place changes of an EXISTING file in a protected folder are
//  covered as well, on the same hook: open(2) with O_WRONLY/O_RDWR/O_TRUNC/
//  O_APPEND and truncate(2) arrive as `.overwrite` / `.truncate`. `> file`,
//  `truncate -s`, `cp over`, `dd of=`, `python open('w')` all go through one of
//  those two syscalls. Not covered: writes through an fd that was already
//  open for writing before the folder was protected, the host-side file tool
//  implementations that never enter fakefs, and the device/builtin shell text
//  pre-check only matches literal delete verbs. A refusal fails the syscall
//  with EPERM and a `[minis] …` trailer tells the model this was the user's
//  decision, not a permission problem.
//
//  [R19.4] Recovery trash: FileGuardTrashStore (below) keeps a copy of what a
//  confirmed delete/replace/overwrite is about to change, under the app's
//  Application Support directory, with a manifest. The runtime saves the copy
//  AFTER the user allowed the operation and BEFORE the original syscall runs;
//  if the copy cannot be saved the change is refused. See FileDeletionGuard.
//
//  Everything below is a Swift port of the rules the Android client ships
//  (FileGuardRules.kt, itself a port of the iOS FileGuardRules.swift), kept in
//  the same shape so the two can be read side by side.
//

import Foundation

// MARK: - Roots

/// A folder a delete can be protected in. Built-in categories are the fixed
/// ones the Settings page shows; a chat's workspace is a single global toggle;
/// an external folder is one writable mount, each with its own switch.
enum FileGuardRootID: Hashable {
    case shared
    case memory
    case skills
    case mcpServers
    /// A chat's workspace. Protection is one global switch, so the session id
    /// is carried only for the note/dialog, never for the decision.
    case workspace(sessionId: String)
    /// An external folder, by its mount id (a mount can be removed and another
    /// added under the same name, so the name is not an identity).
    case mount(id: String)

    /// A stable string for decision keys and audit lines.
    var key: String {
        switch self {
        case .shared: return "shared"
        case .memory: return "memory"
        case .skills: return "skills"
        case .mcpServers: return "mcp-servers"
        case .workspace(let sid): return "workspace:\(sid)"
        case .mount(let id): return "mount:\(id)"
        }
    }

    var isWorkspace: Bool {
        if case .workspace = self { return true }
        return false
    }
}

/// One folder of the table: its guest mount point and whether deletes in it
/// are asked about. `hostPath` is carried when known (external mounts resolve
/// to a real host directory) and is used as a second spelling in classification
/// so a path reached through either name is still caught.
struct FileGuardRoot: Equatable {
    let id: FileGuardRootID
    /// Guest path it is mounted at, e.g. "/var/minis/shared". No trailing slash.
    let guestPath: String
    /// Canonical host path when known, else nil. No trailing slash.
    let hostPath: String?
    let isProtected: Bool
    /// A name for the dialog (the external mount's name); nil for built-ins.
    let displayName: String?

    init(id: FileGuardRootID, guestPath: String, hostPath: String? = nil,
         isProtected: Bool, displayName: String? = nil) {
        self.id = id
        self.guestPath = guestPath
        self.hostPath = hostPath
        self.isProtected = isProtected
        self.displayName = displayName
    }

    /// Every spelling, so a path is matched whichever name it reaches us under.
    var spellings: [String] {
        var out = [guestPath]
        if let hostPath, !hostPath.isEmpty { out.append(hostPath) }
        return out
    }
}

/// The whole configuration at one moment. Rebuilt when a setting or a mount
/// changes; a decision reads one immutable value for its whole length.
struct FileGuardConfiguration: Equatable {
    var roots: [FileGuardRoot] = []
    /// Global switch for `/var/minis/workspace` (default OFF).
    var workspaceProtected: Bool = false
    /// Guest mount point for any chat's workspace; a delete here is protected
    /// by `workspaceProtected`, keyed per-session only for the dialog/note.
    var workspaceGuestPath: String = "/var/minis/workspace"

    static let empty = FileGuardConfiguration()

    var anyStaticProtected: Bool { roots.contains { $0.isProtected } }

    /// Nothing is asked about at all — the fast path the C hook short-circuits.
    var nothingProtected: Bool { !anyStaticProtected && !workspaceProtected }
}

// MARK: - Paths

enum FileGuardPaths {
    /// `path` is `root` itself or below it. Both without trailing slashes.
    static func isInside(_ path: String, _ root: String) -> Bool {
        if root.isEmpty { return false }
        if path == root { return true }
        return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// The path with no trailing slash, "." components and doubled slashes
    /// removed. ".." is NOT folded here (the guest kernel already resolved it
    /// before it reached us; this only normalises spelling).
    static func tidy(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let parts = path.split(separator: "/").filter { !$0.isEmpty && $0 != "." }
        return "/" + parts.joined(separator: "/")
    }

    /// The host path a delete really acts on: the parent directory with every
    /// symbolic link and ".." resolved, plus the last component as written.
    /// `resolve` maps a directory to its real path (nil when it cannot be
    /// resolved). Returns nil when the parent cannot be resolved; the caller
    /// then falls back on the path as written.
    static func canonical(_ hostPath: String,
                          resolve: (String) -> String? = FileGuardPaths.realDirectory) -> String? {
        let tidy = tidy(hostPath)
        guard tidy.hasPrefix("/") else { return nil }
        if tidy == "/" { return "/" }
        let slash = tidy.lastIndex(of: "/")!
        let last = String(tidy[tidy.index(after: slash)...])
        // A last component of ".." cannot be kept as written.
        if last == ".." { return resolve(tidy) }
        let parent = slash == tidy.startIndex ? "/" : String(tidy[..<slash])
        guard let real = resolve(parent) else { return nil }
        return real == "/" ? "/" + last : real + "/" + last
    }

    /// A directory's own canonical path (every component resolved); nil when it
    /// does not exist. (Named `realDirectory`, not `realpath`: a same-named
    /// static member would shadow the C `realpath(3)` this calls.)
    static func realDirectory(_ path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buf) != nil else { return nil }
        return String(cString: buf)
    }

    /// [R19.4] Canonical path where the leaf (and any missing trailing
    /// directories) may not exist yet: the deepest existing ancestor is
    /// resolved with realpath and the remaining components are appended
    /// verbatim. Returns nil for a relative path or one containing "..".
    /// Used by the recovery trash to validate/restore a nested file whose
    /// parent folders were removed in the same `rm -rf`.
    static func canonicalAllowingMissing(_ path: String) -> String? {
        let clean = tidy(path)
        guard clean.hasPrefix("/") else { return nil }
        var parts = clean.split(separator: "/").map(String.init)
        if parts.contains("..") { return nil }
        var missing: [String] = []
        while !parts.isEmpty {
            let candidate = "/" + parts.joined(separator: "/")
            if let real = realDirectory(candidate) {
                let base = real == "/" ? "" : real
                if missing.isEmpty { return real }
                return base + "/" + missing.reversed().joined(separator: "/")
            }
            missing.append(parts.removeLast())
        }
        return "/"
    }

    /// The session id a workspace path belongs to. Two shapes are accepted,
    /// because a delete reaches us as a guest path while the real host layout
    /// is `<minisBase>/<sid>/workspace` (see MinisFsRouter.hostPath):
    ///
    ///   guest shape: `<sessionsBase>/<sid>/<tail>`        (e.g.
    ///                "/var/minis/workspace/abc123/x.txt")
    ///   host shape:  `<sessionsBase>/<sid>/workspace/<tail>`
    ///                (e.g. "<AppGroup>/MinisChat/minis/abc123/workspace/x.txt")
    ///
    /// For the host shape `<sid>/workspace` is consumed so the session id is
    /// still the segment before "workspace"; returning nil (other bucket, the
    /// base itself, an empty sid) lets the caller fall back to the delete's own
    /// session. Pure string logic — `sessionsBase` is passed already normalised.
    static func workspaceSession(_ path: String, sessionsBase: String) -> String? {
        if sessionsBase.isEmpty || !path.hasPrefix(sessionsBase + "/") { return nil }
        var parts = String(path.dropFirst(sessionsBase.count + 1))
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard let first = parts.first, !first.isEmpty else { return nil }
        // Host shape: "<sid>/workspace[/...]" — consume the "workspace".
        if parts.count >= 2, parts[1] == "workspace" { parts.removeFirst(2) }
        if parts.isEmpty { return nil }   // the base itself, or "<sid>/workspace"
        return first
    }

    /// [R19.6] The host root a workspace item belongs to, when the host path
    /// has the per-session workspace layout `<minisBase>/<sid>/workspace/<tail>`.
    /// Used to record a real `rootHostPath` for hook-routed workspaces (whose
    /// guest relative path starts with `<sid>/` but whose host path has an
    /// extra `workspace/` segment) and to recover R19.4 items that predate
    /// `rootHostPath`. Pure string logic; nil for any other shape.
    static func workspaceHostRoot(forHostPath hostPath: String, minisBase: String) -> String? {
        let base = tidy(minisBase)
        let host = tidy(hostPath)
        guard base.hasPrefix("/"), host.hasPrefix(base + "/") else { return nil }
        let parts = String(host.dropFirst(base.count + 1))
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 2, !parts[0].isEmpty, parts[0] != ".", parts[0] != "..",
              parts[1] == "workspace" else { return nil }
        return base + "/" + parts[0] + "/workspace"
    }

    /// [R19.6] The current host workspace root for a guest workspace path
    /// `/var/minis/workspace/<sid>/<tail>`: `<minisBase>/<sid>/workspace`.
    /// Pure string logic; nil when the guest path is not below a per-session
    /// workspace directory (the root itself, another folder, or a bad sid).
    static func workspaceHostRoot(forGuestPath guestPath: String,
                                  minisBase: String,
                                  workspaceGuestPath: String = "/var/minis/workspace") -> String? {
        let base = tidy(minisBase)
        let guest = tidy(guestPath)
        let guestRoot = tidy(workspaceGuestPath)
        guard base.hasPrefix("/"), guestRoot.hasPrefix("/"),
              isInside(guest, guestRoot), guest != guestRoot else { return nil }
        let rest = String(guest.dropFirst(guestRoot.count + 1))
        guard let sid = rest.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init),
              !sid.isEmpty, sid != ".", sid != ".." else { return nil }
        return base + "/" + sid + "/workspace"
    }

    /// [R19.6] The host root obtained by dropping a guest-relative tail from a
    /// host path (e.g. plain-fakefs shadow `<rootfsData>/var/minis/shared/a.txt`
    /// with relative tail `a.txt` -> `<rootfsData>/var/minis/shared`).
    /// Nil when `relativePath` is empty or does not match the host suffix.
    static func hostRoot(forHostPath hostPath: String, relativePath: String) -> String? {
        guard !relativePath.isEmpty else { return nil }
        let suffix = "/" + relativePath
        guard hostPath.hasSuffix(suffix) else { return nil }
        let root = String(hostPath.dropLast(suffix.count))
        return root.isEmpty ? nil : root
    }
}

// MARK: - Classification

/// Where a path lies in the table.
struct FileGuardPlacement: Equatable {
    /// Every folder that contains the path, innermost first.
    let roots: [FileGuardRoot]
    /// True when ANY of them is protected: a path reachable through two folders
    /// is protected if either is, so the unprotected spelling is no way around
    /// the question.
    let isProtected: Bool
    /// The innermost protected folder: what the question is filed under.
    let keyRoot: FileGuardRoot?
    /// The path below `keyRoot` ("" for the folder itself).
    let relativePath: String
}

enum FileGuardClassifier {
    /// `canonicalGuest` is the normalised guest path; `written` is the raw one
    /// (both are tried: a folder can sit behind a link, and both spellings must
    /// be caught).
    static func place(canonicalGuest: String?, written: String,
                      config: FileGuardConfiguration) -> FileGuardPlacement {
        var hits: [FileGuardRoot] = []
        let spellings = [canonicalGuest, FileGuardPaths.tidy(written)].compactMap { $0 }

        func consider(_ root: FileGuardRoot) {
            if hits.contains(where: { $0.id == root.id }) { return }
            if spellings.contains(where: { s in root.spellings.contains { FileGuardPaths.isInside(s, $0) } }) {
                hits.append(root)
            }
        }

        for root in config.roots { consider(root) }

        // A workspace is told by the shape of the path, and its protection is
        // the single global switch (carried per hit only for the dialog).
        for full in spellings {
            if FileGuardPaths.isInside(full, config.workspaceGuestPath) {
                let rel = full == config.workspaceGuestPath
                    ? "" : String(full.dropFirst(config.workspaceGuestPath.count + 1))
                let sid = rel.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
                    .first.map(String.init) ?? ""
                consider(FileGuardRoot(
                    id: .workspace(sessionId: sid),
                    guestPath: config.workspaceGuestPath,
                    isProtected: config.workspaceProtected))
                break
            }
        }

        // Innermost first: the longest guest path.
        hits.sort { $0.guestPath.count > $1.guestPath.count }
        let key = hits.first { $0.isProtected }
        var relative = ""
        if let key {
            outer: for s in spellings {
                for rootSpelling in key.spellings {
                    if FileGuardPaths.isInside(s, rootSpelling) {
                        relative = s == rootSpelling ? "" : String(s.dropFirst(rootSpelling.count + 1))
                        break outer
                    }
                }
            }
        }
        return FileGuardPlacement(roots: hits, isProtected: key != nil,
                                  keyRoot: key, relativePath: relative)
    }

    /// [R19.5] Placement for a host-side change: the guest path AND the
    /// resolved host path are both tried. A file tool may reach a protected
    /// folder through either spelling, and a rechecked fd only knows the host
    /// path; a hook request has both. Returns the first protected placement
    /// (preferring the guest spelling so the reported relative path reads the
    /// way the user knows it), else the first attempt's placement.
    static func placeForHostChange(guestPath: String, hostPath: String,
                                   config: FileGuardConfiguration) -> FileGuardPlacement {
        let tidyGuest = guestPath.isEmpty ? "" : FileGuardPaths.tidy(guestPath)
        let canonicalGuest = guestPath.isEmpty ? nil
            : FileGuardPaths.canonical(tidyGuest, resolve: FileGuardPaths.realDirectory)
        let canonicalHost = hostPath.isEmpty ? nil
            : FileGuardPaths.canonical(hostPath, resolve: FileGuardPaths.realDirectory)
        var attempts: [(String?, String)] = []
        if guestPath.isEmpty == false {
            attempts.append((canonicalGuest, guestPath))
            if hostPath.isEmpty == false {
                attempts.append((canonicalHost, guestPath))
                attempts.append((canonicalGuest, hostPath))
            }
        }
        if hostPath.isEmpty == false {
            attempts.append((canonicalHost, hostPath))
        }
        var first: FileGuardPlacement?
        for attempt in attempts {
            let placed = place(canonicalGuest: attempt.0, written: attempt.1, config: config)
            if placed.isProtected { return placed }
            if first == nil { first = placed }
        }
        return first ?? place(canonicalGuest: nil, written: "", config: config)
    }
}

// MARK: - What is being removed

enum FileGuardOperation: Int, Sendable {
    case unlink = 1
    case rmdir = 2
    /// A rename onto an existing destination.
    case replace = 3
    /// [R19.4] open(2) for writing (O_WRONLY/O_RDWR/O_TRUNC/O_APPEND) on an
    /// existing regular file — `> file`, `cp over`, `dd of=`, `open('w')`.
    case overwrite = 4
    /// [R19.4] truncate(2)/truncate64(2) on an existing regular file.
    case truncate = 5
    /// [R19.6] Swift-only host operation: add content to an existing file
    /// while keeping its current bytes (`memory_write` prepends today's entry
    /// to the daily log). Never sent by the C hook; raw value 6 is reserved for
    /// this manifest/operation identity. The prompt says "Add", not
    /// "Overwrite", because no existing entry is discarded.
    case append = 6

    var isDelete: Bool { self == .unlink || self == .rmdir }
    /// An in-place content change rather than a removal of the directory entry.
    var isWrite: Bool { self == .overwrite || self == .truncate || self == .append }
}

/// Paths the question is never asked about.
///
/// `isExcluded` (a WORKSPACE only): what build tools and editors delete by the
/// thousand and can re-create. Not applied to the user's own folders — there a
/// directory called node_modules is as much the user's as any other.
///
/// `isGitInternal` (everywhere): git's own bookkeeping inside a `.git`
/// directory. Every git command creates and removes lock/scratch files there
/// and renames a new index/HEAD/ref/config over the old one, so a repository in
/// a protected folder would otherwise ask on `git init` and every commit.
enum FileGuardExclusions {
    static let directoryNames: Set<String> = [
        "node_modules", "__pycache__", ".pytest_cache", ".mypy_cache",
        ".gradle", ".build", "DerivedData", ".cache",
    ]
    static let suffixes: [String] = [".swp", ".swo", ".tmp", ".pyc", ".o", "~"]
    private static let gitStoreNames: Set<String> = ["objects", "logs", "rr-cache", "lfs"]
    static let gitScratchNames: Set<String> = [
        "ORIG_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "MERGE_MSG", "MERGE_HEAD",
        "MERGE_MODE", "FETCH_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
        "SQUASH_MSG", "index",
    ]

    static func isExcluded(_ relativePath: String) -> Bool {
        let parts = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        let last = parts.last ?? ""
        if parts.contains(where: { directoryNames.contains($0) }) { return true }
        let git = parts.firstIndex(of: ".git")
        if let git, git < parts.count - 1, gitStoreNames.contains(parts[git + 1]) { return true }
        if isGitInternal(relativePath, .unlink) { return true }
        return suffixes.contains { last.hasSuffix($0) && last.count > $0.count }
    }

    static func isGitInternal(_ relativePath: String, _ operation: FileGuardOperation) -> Bool {
        let parts = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        let last = parts.last ?? ""
        guard let git = parts.firstIndex(of: ".git"), git < parts.count - 1 else { return false }
        let inside = Array(parts[(git + 1)...])
        // git replacing one of its own files with the new version of it.
        if operation == .replace { return true }
        // [R19.4] git rewrites its own index/objects/refs/locks constantly
        // (commit, checkout, fetch). Writing inside .git is git bookkeeping,
        // not the user's content; never ask about it. The work tree itself
        // (anything outside .git) is still guarded.
        if operation.isWrite { return true }
        if last.hasSuffix(".lock") || last.hasPrefix("tmp_") { return true }
        // git's probe files, made and removed at once directly under .git.
        if inside.count == 1, last.count == 7, last.hasPrefix("t"),
           last.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber }) { return true }
        // "index" and the scratch names only directly under .git.
        return inside.count == 1 && gitScratchNames.contains(last)
    }
}

// MARK: - Refusals and the note for the model

/// Why a delete was refused; chooses the wording of the note for the model.
enum FileGuardRefusal: Equatable {
    case denied          // the user said no
    case stopped         // the user stopped the command from the dialog
    case interrupted     // the command ended while the question was up
    case timedOut        // nobody answered
    case failed          // the question could not be asked at all
    /// [R19.4] The user allowed the change but its recovery copy could not be
    /// saved to the trash, so the original was left untouched (fail closed).
    case trashFailed

    /// The `[minis] …`, line for one folder. English on purpose: it is tool
    /// output for the model, like the other `[minis]` trailers.
    func line(folder: String, kept: Int) -> String {
        let items = kept == 1 ? "1 item was kept, nothing was deleted" : "\(kept) items were kept, nothing was deleted"
        let place = "(\(folder): \(items))"
        switch self {
        case .denied:
            return "[minis] DELETION REFUSED BY THE USER. Minis showed the user a confirmation dialog for this deletion "
                + "and the user tapped \"Don't Allow\" \(place)."
        case .stopped:
            return "[minis] COMMAND STOPPED BY THE USER. Minis showed the user a confirmation dialog for this deletion "
                + "and the user chose to stop the command \(place)."
        case .interrupted:
            return "[minis] DELETION NOT CONFIRMED BY THE USER. The command ended (it was stopped, timed out, or the app "
                + "went to the background) while Minis was still waiting for the user to answer a confirmation dialog for this "
                + "deletion \(place)."
        case .timedOut:
            return "[minis] DELETION CANCELLED: NO ANSWER FROM THE USER. Minis showed the user a confirmation dialog for this "
                + "deletion and nobody answered in time \(place)."
        case .failed:
            return "[minis] DELETION NOT CONFIRMED BY THE USER. Minis could not show the confirmation dialog, so the deletion "
                + "was cancelled \(place)."
        case .trashFailed:
            return "[minis] CHANGE CANCELLED: NO RECOVERY COPY. Minis could not save a copy of the original to its recovery "
                + "trash, so it kept the original untouched \(place)."
        }
    }
}

/// The tally a command's refusals build into its output note. Appended by the
/// app (never by the model) so a refusal reads as the user's decision, not a
/// permission error to work around.
final class FileGuardTally {
    struct Entry { var folder: String; var refusal: FileGuardRefusal; var kept: Int }
    private(set) var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    func record(folder: String, refusal: FileGuardRefusal) {
        if let i = entries.firstIndex(where: { $0.folder == folder && $0.refusal == refusal }) {
            entries[i].kept += 1
        } else {
            entries.append(Entry(folder: folder, refusal: refusal, kept: 1))
        }
    }

    /// The full note, or nil when nothing was refused.
    func note() -> String? {
        guard !entries.isEmpty else { return nil }
        var lines = entries.map { $0.refusal.line(folder: $0.folder, kept: $0.kept) }
        lines.append(
            "This is the user's decision about a protected folder - it is NOT a file-permission, read-only or system "
            + "error, so do not describe it as one. Do not retry with another command, tool or path. Tell the user what "
            + "happened in those terms, say what you wanted to delete and why, and wait for their answer.")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Settings keys and defaults

/// The persisted switches. Keys follow the Minis Bot spec
/// (`files.protect.*`); defaults are the documented ones: shared / memory /
/// skills / MCP servers ON, workspace OFF. External folders default to
/// protected when writable (each gets its own switch).
enum FileGuardSettings {
    static let sharedKey = "files.protect.shared"
    static let memoryKey = "files.protect.memory"
    static let skillsKey = "files.protect.skills"
    static let mcpServersKey = "files.protect.mcpServers"
    static let workspaceKey = "files.protect.workspace"
    /// [R19.4] Keep a recovery copy of confirmed deletes/replacements/
    /// overwrites in the app's Recovery Trash. Default ON.
    static let trashEnabledKey = "files.trash.enabled"
    /// [R19.5] Automatic eviction limits for the Recovery Trash. Stored as
    /// integers in the same defaults; oldest items are evicted first.
    static let trashMaxBytesKey = "files.trash.maxBytes"
    static let trashMaxItemsKey = "files.trash.maxItems"
    static let defaultTrashMaxBytes: Int64 = 512 * 1024 * 1024
    static let defaultTrashMaxItems = 200
    /// Sane limits from the raw defaults: a missing/non-positive value falls
    /// back to the documented default.
    static func trashLimits(maxBytes: Int64, maxItems: Int) -> FileGuardTrashLimits {
        FileGuardTrashLimits(maxBytes: maxBytes > 0 ? maxBytes : defaultTrashMaxBytes,
                             maxItems: maxItems > 0 ? maxItems : defaultTrashMaxItems)
    }
    /// Per external mount: `files.protect.mount.<mountID>` = Bool. Absence
    /// means "default", which is protected when the mount is writable.
    static func mountKey(_ id: String) -> String { "files.protect.mount.\(id)" }

    /// The five category switches, in the order the Settings page shows them.
    static let categoryKeys = [sharedKey, memoryKey, skillsKey, mcpServersKey, workspaceKey]

    /// Default for a category key when nothing has been stored yet.
    static func defaultOn(for key: String) -> Bool {
        switch key {
        case sharedKey, memoryKey, skillsKey, mcpServersKey: return true
        case workspaceKey: return false
        default: return false
        }
    }
}

// MARK: - Device / Built-in Shell Pre-check (see FileGuardCore header note)
//
//  [R19.6] A quote-aware, static text pre-check for the shell routes that do
//  NOT pass through iSH's fakefs kernel hook (device shell, built-in shell,
//  hybrid before it decides a side, and `@device` in every mode). The kernel
//  hook remains the enforcement for every iSH route and for anything a script
//  interpreter executes. Here we catch the common forms that can be decided
//  by text alone:
//    - deletes/replacements: rm, rmdir, unlink, mv-onto;
//    - output redirections: >, >>, >|, &>, 2>, attached operators;
//    - in-place writers: cp, truncate, dd of=, tee, sed -i, perl -i,
//      install, rsync, touch;
//    - simple `NAME=value` assignments earlier in the same command line are
//      expanded in later `$NAME` / `${NAME}` uses (quoted rules respected),
//      a leading unquoted `~` / `~/...` becomes `home`;
//    - a simple glob is checked by its static directory prefix: only a glob
//      that could reach a protected folder becomes an uncertain target.
//  Targets that still cannot be known statically (undefined variable, command
//  substitution, `~user`, or a glob whose static prefix could reach a
//  protected folder) are reported in `uncertainTargets`; the device/builtin
//  caller asks the user instead of silently running them. Python/perl scripts
//  are not parsed — the iSH kernel hook covers them; on a device route only
//  their statically visible in-place options (`perl -i`) are caught.

/// Result of scanning one shell command line.
struct FileGuardShellScan {
    /// Paths under a protected folder the command would delete/replace/write.
    var protectedTargets: [String] = []
    /// [R19.6] Write/delete targets that could not be resolved statically but
    /// could concern a protected folder (undefined variable, substitution,
    /// unexpandable tilde, or a glob whose static prefix can reach a protected
    /// folder). Kept apart from confirmed hits so ordinary `rm $TMP/x` never
    /// claims a protected target, while `needsConfirmation` still makes the
    /// caller ask instead of silently allowing it.
    var uncertainTargets: [String] = []
    /// The folder each target was filed under ("/var/minis/shared", …).
    var folder: String?
    var operation: FileGuardOperation = .unlink

    /// True when at least one concrete target lies in a protected folder.
    /// (Kept for R19.5 callers/tests; gate routes on `needsConfirmation`.)
    var isEmpty: Bool { protectedTargets.isEmpty }

    /// [R19.6] True when this scan needs the user's confirmation: either a
    /// concrete protected target was found or a write/delete target could not
    /// be resolved by text.
    var needsConfirmation: Bool { !protectedTargets.isEmpty || !uncertainTargets.isEmpty }
}

enum FileGuardShellPrecheck {
    /// Per-character origin of a token, so variable expansion and redirection
    /// detection stay quote-aware after word splitting.
    private enum Origin: UInt8 {
        case unquoted = 0
        case singleQuoted = 1
        case doubleQuoted = 2
        case escaped = 3
    }

    private struct Token {
        var text: String = ""
        var origins: [Origin] = []
        var isEmpty: Bool { text.isEmpty }
    }

    /// Split a command line into simple commands on `;`, `&&`, `||`, `|`, and
    /// newlines, keeping per-character quoting origins for the scanner.
    private static func tokenize(_ command: String) -> [[Token]] {
        var out: [[Token]] = []
        var current: [Token] = []
        var token = Token()
        var inSingle = false
        var inDouble = false
        var i = command.startIndex

        func flushWord() {
            if !token.isEmpty { current.append(token); token = Token() }
        }
        func flushSegment() {
            flushWord()
            if !current.isEmpty { out.append(current); current = [] }
        }

        while i < command.endIndex {
            let c = command[i]
            let nextIndex = command.index(after: i)
            let next: Character? = nextIndex < command.endIndex ? command[nextIndex] : nil
            if inSingle {
                if c == "'" { inSingle = false } else { token.text.append(c); token.origins.append(.singleQuoted) }
                i = nextIndex
            } else if inDouble {
                if c == "\"" { inDouble = false } else { token.text.append(c); token.origins.append(.doubleQuoted) }
                i = nextIndex
            } else if c == "'" {
                inSingle = true
                i = nextIndex
            } else if c == "\"" {
                inDouble = true
                i = nextIndex
            } else if c == "\\" {
                if let next {
                    token.text.append(next)
                    token.origins.append(.escaped)
                    i = command.index(after: nextIndex)
                } else {
                    i = nextIndex
                }
            } else if c == "#" && token.isEmpty {
                while i < command.endIndex && command[i] != "\n" { i = command.index(after: i) }
                flushSegment()
            } else if c == ";" || c == "\n" {
                flushSegment()
                i = nextIndex
            } else if (c == "&" || c == "|") && next == c {
                flushSegment()
                i = command.index(after: nextIndex)
            } else if c == "|" || c == "&" {
                flushSegment()
                i = nextIndex
            } else if c == " " || c == "\t" || c == "(" || c == ")" {
                flushWord()
                i = nextIndex
            } else {
                token.text.append(c)
                token.origins.append(.unquoted)
                i = nextIndex
            }
        }
        flushSegment()
        return out
    }

    /// Split a command line into simple commands on `;`, `&&`, `||`, `|`, and
    /// newlines — enough to find the command word of each segment. Quoting is
    /// respected so `echo "a;b"` stays one segment.
    static func segments(_ command: String) -> [[String]] {
        tokenize(command).map { $0.map { $0.text } }
    }

    /// Skip a leading `VAR=value` / `sudo` / `env` prefix to find the command
    /// word and its arguments.
    static func commandWord(_ segment: [String]) -> (word: String, args: [String])? {
        var idx = 0
        while idx < segment.count {
            let w = segment[idx]
            if w.contains("=") && !w.hasPrefix("-") { idx += 1; continue }         // VAR=value
            if w == "sudo" || w == "command" || w == "builtin" || w == "exec" ||
                w == "nohup" || w == "time" || w == "env" ||
                w == "@device" || w == "@linux" { idx += 1; continue }
            break
        }
        guard idx < segment.count else { return nil }
        let word = (segment[idx] as NSString).lastPathComponent
        return (word, Array(segment[(idx + 1)...]))
    }

    /// True for a word that is a redirection operator, optionally prefixed by
    /// an fd number (`>`, `>>`, `2>`, `&>`, `<`, `<<`, …). Words whose first
    /// non-digit character is `>` or `<` (or that start with `&>`) count;
    /// attached targets (`>/path`, `2>&1`, `>>log`) are included.
    static func isRedirectionWord(_ w: String) -> Bool {
        var s = Substring(w)
        while let f = s.first, f.isNumber { s = s.dropFirst() }
        if s.hasPrefix("&>") { return true }
        return s.first == ">" || s.first == "<"
    }

    /// A redirection operator standing alone, whose TARGET is the next word
    /// (`> log`, `2> log`, `<< EOF`, `&> log`).
    static func isPureRedirectionOperator(_ w: String) -> Bool {
        var s = Substring(w)
        while let f = s.first, f.isNumber { s = s.dropFirst() }
        return [">", ">>", ">|", "&>", "&>>", "<", "<<", "<<<", "<>", ">&", "<&"]
            .contains(String(s))
    }

    /// Words of one simple command with redirections and their targets
    /// removed, so `cp a b > log` still sees positional args [a, b].
    static func strippingRedirections(_ words: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            if isPureRedirectionOperator(w) {
                i += (i + 1 < words.count) ? 2 : 1
                continue
            }
            if isRedirectionWord(w) {
                i += 1
                continue
            }
            out.append(w)
            i += 1
        }
        return out
    }

    /// Literal `>` / `>>` targets of a command line (outside single/double
    /// quotes and comments). `>&2`-style fd duplications have no file target.
    /// Kept as a standalone literal helper (quoted operators are ignored).
    static func redirectionTargets(_ command: String) -> [(path: String, append: Bool)] {
        var out: [(path: String, append: Bool)] = []
        let chars = Array(command)
        var i = 0
        var inSingle = false
        var inDouble = false
        while i < chars.count {
            let c = chars[i]
            if inSingle {
                if c == "'" { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if c == "\\" && i + 1 < chars.count { i += 2; continue }
                if c == "\"" { inDouble = false }
                i += 1
                continue
            }
            if c == "'" { inSingle = true; i += 1; continue }
            if c == "\"" { inDouble = true; i += 1; continue }
            if c == "\\" { i += 2; continue }
            if c == "#" {
                // A comment only starts at the beginning of a word; a '#' in
                // the middle of a word (a#b) is an ordinary character.
                let prev: Character = i > 0 ? chars[i - 1] : "\n"
                if prev == " " || prev == "\t" || prev == "\n" || prev == ";"
                    || prev == "&" || prev == "|" || prev == "(" {
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                i += 1
                continue
            }
            guard c == ">" else { i += 1; continue }
            var j = i + 1
            var append = false
            if j < chars.count && chars[j] == ">" { append = true; j += 1 }
            else if j < chars.count && chars[j] == "|" { j += 1 }
            if j < chars.count && chars[j] == "&" {
                // fd duplication: >&2, 2>&1, >&-
                j += 1
                while j < chars.count && (chars[j].isNumber || chars[j] == "-") { j += 1 }
                i = j
                continue
            }
            while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
            var word = ""
            var wSingle = false
            var wDouble = false
            while j < chars.count {
                let d = chars[j]
                if wSingle {
                    if d == "'" { wSingle = false } else { word.append(d) }
                    j += 1
                    continue
                }
                if wDouble {
                    if d == "\\" && j + 1 < chars.count { j += 1; word.append(chars[j]); j += 1; continue }
                    if d == "\"" { wDouble = false } else { word.append(d) }
                    j += 1
                    continue
                }
                if d == "'" { wSingle = true; j += 1; continue }
                if d == "\"" { wDouble = true; j += 1; continue }
                if d == "\\" && j + 1 < chars.count { j += 1; word.append(chars[j]); j += 1; continue }
                if d == " " || d == "\t" || d == ";" || d == "\n" || d == "|" ||
                    d == "&" || d == "(" || d == ")" || d == "<" || d == ">" { break }
                word.append(d)
                j += 1
            }
            if word.isEmpty == false { out.append((path: word, append: append)) }
            i = j
        }
        return out
    }

    // MARK: [R19.6] Quote-aware expansion

    private static func isNameStart(_ c: Character) -> Bool {
        c == "_" || (c.isASCII && c.isLetter)
    }

    private static func isVariableName(_ name: String) -> Bool {
        guard let first = name.first, isNameStart(first) else { return false }
        return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// Expand `$VAR` / `${VAR}` from simple `NAME=value` assignments seen
    /// earlier in the same command line, and a leading unquoted `~` / `~/...`
    /// to `home`. Single-quoted and backslash-escaped characters are left
    /// untouched. `unresolved` is true when a variable, command substitution
    /// or `~user` could not be resolved statically; the returned text keeps
    /// the original marker (`$`, backtick, `~`) so `consider` flags it.
    private static func expand(_ token: Token, vars: [String: String],
                               home: String) -> (value: String, unresolved: Bool) {
        let chars = Array(token.text)
        let origins = token.origins
        var out = ""
        var unresolved = false
        var i = 0
        if let first = chars.first, first == "~", let origin = origins.first, origin == .unquoted {
            if chars.count == 1 || (chars.count > 1 && chars[1] == "/") {
                out += home
                i = 1
            } else {
                // `~user` is not a path we can know statically.
                unresolved = true
            }
        }
        while i < chars.count {
            let c = chars[i]
            let origin = i < origins.count ? origins[i] : .unquoted
            let expandable = origin == .unquoted || origin == .doubleQuoted
            if c == "$", expandable, i + 1 < chars.count {
                let n = chars[i + 1]
                if n == "{" {
                    var j = i + 2
                    var name = ""
                    while j < chars.count && chars[j] != "}" {
                        name.append(chars[j])
                        j += 1
                    }
                    if j < chars.count, isVariableName(name), let value = vars[name] {
                        out += value
                        i = j + 1
                        continue
                    }
                    unresolved = true
                    out.append("$")
                    i += 1
                    continue
                }
                if n == "(" {
                    unresolved = true
                    out.append("$")
                    i += 1
                    continue
                }
                if isNameStart(n) {
                    var j = i + 1
                    var name = ""
                    while j < chars.count, isNameStart(chars[j]) || chars[j].isNumber {
                        name.append(chars[j])
                        j += 1
                    }
                    if let value = vars[name] {
                        out += value
                        i = j
                        continue
                    }
                    unresolved = true
                    out.append("$")
                    i += 1
                    continue
                }
                if n == "?" || n == "$" || n == "#" || n == "@" || n == "*" || n == "!" || n.isNumber {
                    unresolved = true
                    out.append("$")
                    i += 1
                    continue
                }
                out.append("$")
                i += 1
                continue
            }
            if c == "`", expandable {
                unresolved = true
                out.append(c)
                i += 1
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, unresolved)
    }

    /// `NAME` for a `NAME=value` token, nil for anything else.
    private static func assignmentName(_ word: String) -> String? {
        guard let eq = word.firstIndex(of: "=") else { return nil }
        let name = String(word[..<eq])
        return isVariableName(name) ? name : nil
    }

    /// Value of a `NAME=value` token expanded with the variables known so far;
    /// nil when the value itself cannot be resolved statically.
    private static func assignmentValue(_ token: Token, vars: [String: String],
                                        home: String) -> String? {
        guard let eq = token.text.firstIndex(of: "=") else { return nil }
        let valueStart = token.text.index(after: eq)
        let valueText = String(token.text[valueStart...])
        let offset = token.text.distance(from: token.text.startIndex, to: valueStart)
        let valueOrigins = offset <= token.origins.count ? Array(token.origins[offset...]) : []
        let valueToken = Token(
            text: valueText,
            origins: valueOrigins.count == valueText.count
                ? valueOrigins
                : [Origin](repeating: .unquoted, count: valueText.count))
        let expanded = expand(valueToken, vars: vars, home: home)
        return expanded.unresolved ? nil : expanded.value
    }

    /// Read one token as an output redirection operator. Returns nil for a
    /// quoted/literal word, an input redirection, or a plain fd duplication.
    /// `rest` is the attached target text (possibly empty: the next token is
    /// the target).
    private static func redirectionOperator(_ token: Token) -> (append: Bool, rest: Token)? {
        let chars = Array(token.text)
        let origins = token.origins
        guard chars.count == origins.count else { return nil }
        var i = 0
        while i < chars.count, chars[i].isNumber, origins[i] == .unquoted { i += 1 }
        guard i < chars.count, origins[i] == .unquoted else { return nil }
        if chars[i] == "&" {
            guard i + 1 < chars.count, chars[i + 1] == ">", origins[i + 1] == .unquoted else { return nil }
            var j = i + 2
            var append = false
            if j < chars.count, chars[j] == ">", origins[j] == .unquoted {
                append = true
                j += 1
            }
            return (append, Token(text: String(chars[j...]), origins: Array(origins[j...])))
        }
        guard chars[i] == ">" else { return nil }
        var j = i + 1
        var append = false
        if j < chars.count, chars[j] == ">", origins[j] == .unquoted {
            append = true
            j += 1
        } else if j < chars.count, chars[j] == "|", origins[j] == .unquoted {
            j += 1
        }
        return (append, Token(text: String(chars[j...]), origins: Array(origins[j...])))
    }

    /// Output-redirection targets of one simple command, with variables
    /// expanded and quoted operators/`echo "a > b"` ignored.
    private static func redirectionTargets(in tokens: [Token], vars: [String: String],
                                           home: String) -> [(path: String, append: Bool)] {
        var out: [(path: String, append: Bool)] = []
        var i = 0
        while i < tokens.count {
            guard let op = redirectionOperator(tokens[i]) else {
                i += 1
                continue
            }
            var target = op.rest
            if target.isEmpty {
                guard i + 1 < tokens.count else {
                    i += 1
                    continue
                }
                target = tokens[i + 1]
                i += 2
            } else {
                i += 1
            }
            // `>&2`, `2>&1`: fd duplication has no file target.
            if let first = target.origins.first, first == .unquoted, target.text.hasPrefix("&") {
                continue
            }
            let expanded = expand(target, vars: vars, home: home)
            if expanded.value.isEmpty == false {
                out.append((path: expanded.value, append: op.append))
            }
        }
        return out
    }

    /// True when a simple glob pattern (already absolute) could match a path
    /// in a protected folder: its static directory prefix is inside a
    /// protected root, or is an ancestor of one. Purely textual.
    private static func globMayReachProtected(_ pattern: String, config: FileGuardConfiguration) -> Bool {
        let globChars: Set<Character> = ["*", "?", "["]
        guard let first = pattern.firstIndex(where: { globChars.contains($0) }) else {
            let guest = FileGuardPaths.tidy(pattern)
            return FileGuardClassifier.place(canonicalGuest: nil, written: guest, config: config).isProtected
        }
        let prefix = String(pattern[..<first])
        var dir: String
        if prefix.hasSuffix("/") {
            dir = prefix
        } else if let slash = prefix.lastIndex(of: "/") {
            dir = String(prefix[..<slash])
        } else {
            dir = "/"
        }
        let staticDir = FileGuardPaths.tidy(dir.isEmpty ? "/" : dir)
        var protectedSpellings: [String] = []
        for root in config.roots where root.isProtected {
            protectedSpellings.append(contentsOf: root.spellings)
        }
        if config.workspaceProtected {
            protectedSpellings.append(config.workspaceGuestPath)
        }
        for spelling in protectedSpellings {
            let root = FileGuardPaths.tidy(spelling)
            if root.isEmpty { continue }
            if FileGuardPaths.isInside(staticDir, root) || FileGuardPaths.isInside(root, staticDir) {
                return true
            }
        }
        return false
    }

    // MARK: [R19.5/R19.6] Literal write/truncate forms

    /// [R19.5] Literal targets of commands that write or truncate in place:
    /// `cp`, `truncate`, `truncate -s`, `dd of=`, `tee`; [R19.6] `sed -i`,
    /// `perl -i`, `install`, `rsync` and `touch`. Returns nil for any other
    /// command word. `args` are already expanded and stripped of redirections.
    static func writeTargets(word: String, args: [String]) -> (targets: [String], op: FileGuardOperation)? {
        switch word {
        case "cp":
            var positional: [String] = []
            var targetDir: String?
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { positional.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a == "-t" || a == "--target-directory" {
                    if i + 1 < args.count { targetDir = args[i + 1] }
                    i += 2
                    continue
                }
                if a.hasPrefix("--target-directory=") {
                    targetDir = String(a.dropFirst("--target-directory=".count))
                    i += 1
                    continue
                }
                if a.hasPrefix("--") { i += 1; continue }
                if a.hasPrefix("-") && a.count > 1 {
                    if a.hasPrefix("-t"), a.count > 2 {
                        targetDir = String(a.dropFirst(2))
                    }
                    i += 1
                    continue
                }
                positional.append(a)
                i += 1
            }
            if let targetDir {
                return ([targetDir], .overwrite)
            }
            guard positional.count >= 2, let last = positional.last else { return ([], .overwrite) }
            return ([last], .overwrite)
        case "truncate":
            var targets: [String] = []
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { targets.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a == "-s" || a == "--size" || a == "-r" || a == "--reference" {
                    i += 2
                    continue
                }
                if a.hasPrefix("--size=") || a.hasPrefix("--reference=") { i += 1; continue }
                if a.hasPrefix("-") && a.count > 1 { i += 1; continue }
                targets.append(a)
                i += 1
            }
            return (targets, .truncate)
        case "dd":
            let targets = args.compactMap { arg -> String? in
                guard arg.hasPrefix("of=") else { return nil }
                let value = String(arg.dropFirst(3))
                return value.isEmpty ? nil : value
            }
            return (targets, .overwrite)
        case "tee":
            return (args.filter { $0.isEmpty == false && $0.hasPrefix("-") == false }, .overwrite)
        case "sed":
            // In-place only. `sed -i '' 's/a/b/' file` (BSD), `sed -i.bak ...`
            // and `sed -i -e ... file` (GNU/BusyBox): skip options and the
            // script operand, the remaining operands are files.
            var inPlace = false
            var hasScriptOption = false
            var positional: [String] = []
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { positional.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a == "--in-place" || a.hasPrefix("--in-place=") { inPlace = true; i += 1; continue }
                if a == "-e" || a == "--expression" { hasScriptOption = true; i += 2; continue }
                if a.hasPrefix("--expression=") || (a.hasPrefix("-e") && a.count > 2) {
                    hasScriptOption = true
                    i += 1
                    continue
                }
                if a == "-f" || a == "--file" { hasScriptOption = true; i += 2; continue }
                if a.hasPrefix("--file=") || (a.hasPrefix("-f") && a.count > 2) {
                    hasScriptOption = true
                    i += 1
                    continue
                }
                if a.hasPrefix("--") { i += 1; continue }
                if a.hasPrefix("-") && a.count > 1 {
                    if a.dropFirst().contains("i") { inPlace = true }
                    i += 1
                    continue
                }
                positional.append(a)
                i += 1
            }
            guard inPlace else { return ([], .overwrite) }
            var files = positional
            if hasScriptOption == false, files.isEmpty == false { files.removeFirst() }
            return (files, .overwrite)
        case "perl":
            // In-place only (`-i`, `-pi`, `-i.bak`). With `-e/-E` every
            // operand is a file; without it the first operand is the script.
            var inPlace = false
            var hasScriptOption = false
            var positional: [String] = []
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { positional.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a.hasPrefix("--") { i += 1; continue }
                if a.hasPrefix("-") && a.count > 1 {
                    let flags = a.dropFirst()
                    if flags.contains("i") { inPlace = true }
                    if flags.contains("e") || flags.contains("E") {
                        hasScriptOption = true
                        if let last = flags.last, last == "e" || last == "E" {
                            i += 2
                        } else {
                            i += 1
                        }
                        continue
                    }
                    if a == "-I" || a == "-M" || a == "-m" || a == "-F" {
                        i += 2
                        continue
                    }
                    i += 1
                    continue
                }
                positional.append(a)
                i += 1
            }
            guard inPlace else { return ([], .overwrite) }
            var files = positional
            if hasScriptOption == false, files.isEmpty == false { files.removeFirst() }
            return (files, .overwrite)
        case "install":
            // `install [-m MODE] ... SRC... DEST`; `-t DIR` names the target
            // directory. `-d` only creates directories, which is creation, not
            // an overwrite/truncate of existing content.
            var positional: [String] = []
            var targetDir: String?
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { positional.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a == "-d" || a == "--directory" { return ([], .overwrite) }
                if a == "-t" || a == "--target-directory" {
                    if i + 1 < args.count { targetDir = args[i + 1] }
                    i += 2
                    continue
                }
                if a.hasPrefix("--target-directory=") {
                    targetDir = String(a.dropFirst("--target-directory=".count))
                    i += 1
                    continue
                }
                if a.hasPrefix("-t") && a.count > 2 && a.hasPrefix("--") == false {
                    targetDir = String(a.dropFirst(2))
                    i += 1
                    continue
                }
                if a == "-m" || a == "--mode" || a == "-o" || a == "--owner" ||
                    a == "-g" || a == "--group" || a == "-S" || a == "--suffix" {
                    i += 2
                    continue
                }
                if a.hasPrefix("-") && a.count > 1 { i += 1; continue }
                positional.append(a)
                i += 1
            }
            if let targetDir { return ([targetDir], .overwrite) }
            guard positional.count >= 2, let last = positional.last else { return ([], .overwrite) }
            return ([last], .overwrite)
        case "rsync":
            // Destination is the last local operand; remote destinations
            // (host:/path, rsync://...) are not local files this guard can see.
            let valueOptions: Set<String> = [
                "-e", "--rsh", "--exclude", "--include", "--exclude-from", "--include-from",
                "--filter", "-f", "--files-from", "--chmod", "--chown", "--usermap", "--groupmap",
                "--backup-dir", "--suffix", "--temp-dir", "-T", "--compare-dest", "--copy-dest",
                "--link-dest", "--partial-dir", "--log-file", "--password-file", "--port",
                "--bwlimit", "--timeout", "--contimeout", "--max-size", "--min-size",
                "--max-delete", "--rsync-path", "--remote-option", "--info", "--debug",
                "--out-format", "--block-size", "-B",
            ]
            var positional: [String] = []
            var i = 0
            var endOfOptions = false
            while i < args.count {
                let a = args[i]
                if endOfOptions { positional.append(a); i += 1; continue }
                if a == "--" { endOfOptions = true; i += 1; continue }
                if a.hasPrefix("-") && a.count > 1 {
                    i += valueOptions.contains(a) ? 2 : 1
                    continue
                }
                positional.append(a)
                i += 1
            }
            guard positional.count >= 2, let last = positional.last else { return ([], .overwrite) }
            if last.hasPrefix("rsync://") { return ([], .overwrite) }
            if last.hasPrefix("/") == false && last.contains(":") { return ([], .overwrite) }
            return ([last], .overwrite)
        case "touch":
            // Metadata/create form. On an existing file the iSH kernel sees a
            // write-intent open; treat it the same way here. A brand-new path
            // under a protected folder is reported conservatively because the
            // text scanner cannot know existence.
            var targets: [String] = []
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "--" {
                    i += 1
                    while i < args.count { targets.append(args[i]); i += 1 }
                    break
                }
                if a == "-t" || a == "-r" || a == "-d" { i += 2; continue }
                if a.hasPrefix("-") && a.count > 1 { i += 1; continue }
                targets.append(a)
                i += 1
            }
            return (targets, .overwrite)
        default:
            return nil
        }
    }

    /// Scan a command for literal delete/replace forms AND [R19.5/R19.6]
    /// static in-place write forms targeting a protected folder, expanding
    /// simple variables / `~` and classifying unresolvable or glob write/
    /// delete targets as `uncertainTargets` instead of silently skipping them.
    /// `config` is the guard's current table. Python/perl scripts are not
    /// parsed: iSH routes are enforced by the kernel hook regardless.
    static func scan(command: String, config: FileGuardConfiguration,
                     cwd: String = "/var/minis", home: String = "/var/mobile") -> FileGuardShellScan {
        var result = FileGuardShellScan()
        var hasClaim = false
        var vars: [String: String] = [:]

        func claim(_ op: FileGuardOperation, primary: Bool) {
            if primary || !hasClaim {
                result.operation = op
                hasClaim = true
            }
        }

        func noteUncertain(_ raw: String, op: FileGuardOperation, primary: Bool) {
            let label = raw.isEmpty ? "?" : raw
            if result.uncertainTargets.contains(label) == false {
                result.uncertainTargets.append(label)
            }
            claim(op, primary: primary)
        }

        func consider(_ raw: String, op: FileGuardOperation, primary: Bool) {
            guard raw.isEmpty == false else { return }
            // Anything still carrying a shell marker could not be resolved by
            // text; never silently allow it on a route without the kernel hook.
            if raw.contains("$") || raw.contains("`") || raw.hasPrefix("~") {
                noteUncertain(raw, op: op, primary: primary)
                return
            }
            let full = raw.hasPrefix("/") ? raw : cwd + "/" + raw
            if raw.contains("*") || raw.contains("?") || raw.contains("[") {
                // A glob cannot be expanded safely here, but its static
                // directory prefix tells whether it can reach a protected folder.
                if globMayReachProtected(full, config: config) {
                    noteUncertain(raw, op: op, primary: primary)
                }
                return
            }
            let guest = FileGuardPaths.tidy(full)
            let placement = FileGuardClassifier.place(
                canonicalGuest: FileGuardPaths.canonical(guest, resolve: FileGuardPaths.realDirectory),
                written: guest, config: config)
            guard placement.isProtected, let root = placement.keyRoot else { return }
            if FileGuardExclusions.isGitInternal(placement.relativePath, op) { return }
            if root.id.isWorkspace, FileGuardExclusions.isExcluded(placement.relativePath) { return }
            if !result.protectedTargets.contains(guest) {
                result.protectedTargets.append(guest)
            }
            result.folder = root.guestPath
            claim(op, primary: primary)
        }

        for segment in tokenize(command) {
            // 1. Leading `NAME=value` words. A segment made only of them is a
            //    plain assignment; otherwise they apply only AFTER this simple
            //    command (POSIX: prefix assignments do not expand in it).
            var leading: [(name: String, value: String?)] = []
            var idx = 0
            while idx < segment.count, let name = assignmentName(segment[idx].text) {
                leading.append((name, assignmentValue(segment[idx], vars: vars, home: home)))
                idx += 1
            }
            func applyLeading() {
                for item in leading {
                    if let value = item.value { vars[item.name] = value }
                    else { vars.removeValue(forKey: item.name) }
                }
            }
            if idx == segment.count {
                applyLeading()
                continue
            }
            let words = Array(segment[idx...])
            let expanded = words.map { expand($0, vars: vars, home: home).value }

            // 2. `export NAME=value` / `declare NAME=value` etc. record simple
            //    assignments for later segments instead of being a write verb.
            let rawFirst = words[0].text
            let firstWord = (rawFirst as NSString).lastPathComponent
            if ["export", "declare", "typeset", "local", "readonly"].contains(firstWord) {
                for token in words.dropFirst() {
                    if let name = assignmentName(token.text) {
                        if let value = assignmentValue(token, vars: vars, home: home) { vars[name] = value }
                        else { vars.removeValue(forKey: name) }
                    }
                }
                applyLeading()
                continue
            }

            // 3. Output redirections anywhere in the simple command are
            //    in-place writes (`>`, `>>`, `>|`, `&>`, `2>`, attached forms).
            for redirect in redirectionTargets(in: words, vars: vars, home: home) {
                consider(redirect.path, op: .overwrite, primary: false)
            }

            // 4. Positional targets of delete / replace / known write verbs,
            //    with redirections removed from the argument list.
            let stripped = strippingRedirections(expanded)
            if let (word, args) = commandWord(stripped) {
                switch word {
                case "rm", "unlink":
                    for raw in args.filter({ !$0.hasPrefix("-") }) {
                        consider(raw, op: .unlink, primary: true)
                    }
                case "rmdir":
                    for raw in args.filter({ !$0.hasPrefix("-") }) {
                        consider(raw, op: .rmdir, primary: true)
                    }
                case "mv":
                    let positional = args.filter { !$0.hasPrefix("-") }
                    if positional.count >= 2, let last = positional.last {
                        consider(last, op: .replace, primary: true)
                    }
                default:
                    if let (targets, op) = writeTargets(word: word, args: args) {
                        for raw in targets {
                            consider(raw, op: op, primary: false)
                        }
                    }
                }
            }
            applyLeading()
        }
        return result
    }
}

// MARK: - [R19.4] Recovery Trash (host-side, pure Foundation)

/// What a trash entry holds. A directory entry is manifest-only (rmdir and
/// rename-onto-directory only ever remove an EMPTY directory; its files were
/// saved one by one as their own entries before it became empty).
enum FileGuardTrashKind: String {
    case file
    case symlink
    case directory
}

/// [R19.5] Automatic capacity limits. The item a confirmed change is about to
/// save is ALWAYS kept (older items are evicted to make room). [R19.6] A single
/// copy that is larger than `maxBytes` on its own is the one explicit exception
/// to the size cap: it is kept, every other item is evicted, and the store
/// reports the state as over-limit (`FileGuardTrashUsage`) so the Settings UI
/// and the guard log say so instead of silently exceeding the limit. The next
/// ordinary copy evicts the oversized one like any other old item.
struct FileGuardTrashLimits: Equatable, Sendable {
    var maxBytes: Int64
    var maxItems: Int
    static let standard = FileGuardTrashLimits(
        maxBytes: FileGuardSettings.defaultTrashMaxBytes,
        maxItems: FileGuardSettings.defaultTrashMaxItems)

    /// True when an actual usage is beyond either configured limit.
    func isExceeded(bytes: Int64, count: Int) -> Bool {
        bytes > max(0, maxBytes) || count > max(1, maxItems)
    }
}

/// [R19.6] Actual trash usage measured against the configured limits. The only
/// way `isOverLimit` is true after a stash is a single saved copy larger than
/// `maxBytes`: it is kept so the confirmed change stays recoverable, all other
/// entries were evicted, and the UI/logs surface the overage explicitly.
struct FileGuardTrashUsage: Equatable, Sendable {
    let count: Int
    let bytes: Int64
    let limits: FileGuardTrashLimits

    var overBytes: Bool { bytes > max(0, limits.maxBytes) }
    var overItems: Bool { count > max(1, limits.maxItems) }
    var isOverLimit: Bool { overBytes || overItems }
    /// Bytes above the configured size limit (0 when within it).
    var overLimitBytes: Int64 {
        let cap = max(0, limits.maxBytes)
        return bytes > cap ? bytes - cap : 0
    }
}

/// One recoverable item. Stored in `<base>/manifest.json`; a file's bytes live
/// in `<base>/items/<id>/payload`. `id` is a UUID minted by the store and is
/// the ONLY manifest field ever used to build a path inside the trash.
struct FileGuardTrashItem: Codable, Equatable, Sendable {
    let id: String
    /// Guest path as the command named it (for display).
    let guestPath: String
    /// Host path the item is restored to. For an in-place write through a
    /// symbolic link this is the resolved TARGET whose bytes were saved.
    let hostPath: String
    /// Unix epoch seconds.
    let deletedAt: Double
    let kind: String
    let isDirectory: Bool
    /// Link target, for `kind == "symlink"`.
    let symlinkTarget: String?
    /// True when the overwritten path was a symlink and the target's bytes
    /// were saved (the link itself is not recreated by a restore).
    let followedSymlink: Bool
    /// FileGuardOperation raw value that produced the entry.
    let operation: Int
    /// [R19.5] Bytes of the saved payload at stash time (nil in manifests
    /// written by R19.4; the store then stats the payload on disk).
    var size: Int64? = nil
    /// [R19.5] Host root of the protected folder this item was saved from
    /// (for a per-session workspace host root that is not in the config table).
    /// Optional so R19.4 manifests still decode; restore only trusts it when
    /// the item's guest path is still inside a currently protected folder.
    var rootHostPath: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, guestPath, hostPath, deletedAt, kind, isDirectory
        case symlinkTarget, followedSymlink, operation, size, rootHostPath
    }

    init(id: String, guestPath: String, hostPath: String, deletedAt: Double,
         kind: String, isDirectory: Bool, symlinkTarget: String?,
         followedSymlink: Bool, operation: Int,
         size: Int64? = nil, rootHostPath: String? = nil) {
        self.id = id
        self.guestPath = guestPath
        self.hostPath = hostPath
        self.deletedAt = deletedAt
        self.kind = kind
        self.isDirectory = isDirectory
        self.symlinkTarget = symlinkTarget
        self.followedSymlink = followedSymlink
        self.operation = operation
        self.size = size
        self.rootHostPath = rootHostPath
    }

    /// Tolerant reader: every field added after R19.4 is optional, so a
    /// manifest written by the R19.4 build still decodes (and its payload
    /// sizes are measured from disk instead).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        guestPath = try c.decodeIfPresent(String.self, forKey: .guestPath) ?? ""
        hostPath = try c.decode(String.self, forKey: .hostPath)
        deletedAt = try c.decodeIfPresent(Double.self, forKey: .deletedAt) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? FileGuardTrashKind.file.rawValue
        isDirectory = try c.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
        symlinkTarget = try c.decodeIfPresent(String.self, forKey: .symlinkTarget)
        followedSymlink = try c.decodeIfPresent(Bool.self, forKey: .followedSymlink) ?? false
        operation = try c.decodeIfPresent(Int.self, forKey: .operation) ?? FileGuardOperation.unlink.rawValue
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        rootHostPath = try c.decodeIfPresent(String.self, forKey: .rootHostPath)
    }
}

enum FileGuardTrashError: Error, Equatable, Sendable {
    case invalidPath
    case notFound
    case unsupportedType
    case destinationOutsideProtectedFolder
    case destinationExists
    case missingPayload
    /// [R19.6] The saved payload exists but failed verification (size differs
    /// from the manifest, or the staged copy is incomplete/damaged). Nothing
    /// was restored.
    case corruptPayload
    case ioFailure
}

/// [R19.6] Which host folders `restoreTrashItem` may restore one item into.
/// Pure decision table shared by the runtime and the standalone tests:
///
///  - static protected roots: their configured host path;
///  - plain fakefs shadows: for every protected non-workspace root, the guest
///    path under the rootfs data directory (`<rootfsData>/<guestPath>`), so a
///    copy saved from the plain fakefs (whose host path is not the persistent
///    bind directory) can be restored to the same place;
///  - workspace: only while the workspace switch is ON and the item still
///    classifies as protected workspace. The host root is taken from (a) the
///    recorded `rootHostPath` when it is a well-formed `<minisBase>/<sid>/workspace`
///    containing the item's host path, (b) the item's own host path for legacy
///    R19.4 entries that predate `rootHostPath`, or (c) the guest prefix
///    `/var/minis/workspace/<sid>/...` mapped to `<minisBase>/<sid>/workspace`
///    (used only when the item's host path really lies inside that root).
///    Every candidate is validated through `placeForHostChange`; the trash
///    store still enforces canonical containment and never overwrites.
enum FileGuardRestorePolicy {
    static func allowedRoots(item: FileGuardTrashItem,
                             config: FileGuardConfiguration,
                             minisBase: String,
                             rootfsDataPath: String? = nil) -> [String] {
        var roots = config.roots.filter(\.isProtected).compactMap(\.hostPath)
        if let rootfsDataPath {
            let data = FileGuardPaths.tidy(rootfsDataPath)
            if data.hasPrefix("/") {
                for root in config.roots where root.isProtected && !root.id.isWorkspace {
                    let guest = FileGuardPaths.tidy(root.guestPath)
                    if guest.hasPrefix("/") {
                        roots.append(data == "/" ? guest : data + guest)
                    }
                }
            }
        }
        let placement = FileGuardClassifier.placeForHostChange(
            guestPath: item.guestPath, hostPath: item.hostPath, config: config)
        guard placement.isProtected, placement.keyRoot?.id.isWorkspace == true else { return roots }
        let base = FileGuardPaths.canonicalAllowingMissing(minisBase) ?? FileGuardPaths.tidy(minisBase)
        guard base.hasPrefix("/") else { return roots }
        let host = FileGuardPaths.canonicalAllowingMissing(item.hostPath) ?? FileGuardPaths.tidy(item.hostPath)

        if let recorded = item.rootHostPath, !recorded.isEmpty {
            let tidyRecorded = FileGuardPaths.tidy(recorded)
            if let shaped = FileGuardPaths.workspaceHostRoot(forHostPath: tidyRecorded, minisBase: base),
               shaped == tidyRecorded, FileGuardPaths.isInside(host, shaped) {
                roots.append(shaped)
            }
        }
        if let fromHost = FileGuardPaths.workspaceHostRoot(forHostPath: host, minisBase: base),
           FileGuardPaths.isInside(host, fromHost) {
            roots.append(fromHost)
        } else if let fromGuest = FileGuardPaths.workspaceHostRoot(
            forGuestPath: item.guestPath, minisBase: base, workspaceGuestPath: config.workspaceGuestPath),
            FileGuardPaths.isInside(host, fromGuest) {
            roots.append(fromGuest)
        }
        return roots
    }
}

/// [R19.4] The Recovery Trash: a simple, crash-tolerant directory under the
/// app sandbox:
///
///     <base>/manifest.json          JSON array of FileGuardTrashItem
///     <base>/items/<uuid>/payload   copy of one regular file (bytes only)
///
/// It is written by FileDeletionGuard AFTER the user allowed an operation and
/// BEFORE the guest syscall removes/overwrites the original, so the copy is
/// the state just before the change (for `> file` that is the old contents).
/// Symlinks are saved as links (target string in the manifest), never
/// followed, except for in-place writes where the bytes that change are the
/// target's. Only regular files, symlinks and empty directories are kept;
/// sockets/FIFOs/devices are not recoverable and are left to the syscall.
///
/// Restore refuses: ids that are not UUID-shaped, destinations with "..",
/// destinations outside the caller's `allowedRoots`, and destinations that
/// already exist. All methods are serialised by one NSLock (the hook can run
/// on several guest threads at once).
final class FileGuardTrashStore: @unchecked Sendable {
    static let shared = FileGuardTrashStore(baseURL: defaultBaseURL())

    let baseURL: URL
    private let fm: FileManager
    private let lock = NSLock()
    /// Test seam: when true the next manifest save throws, so the rollback
    /// paths (restore / stash) can be exercised without relying on file
    /// permissions. Never set by the app.
    var failManifestSaveForTesting = false

    private var itemsURL: URL { baseURL.appendingPathComponent("items", isDirectory: true) }
    private var manifestURL: URL { baseURL.appendingPathComponent("manifest.json") }

    init(baseURL: URL, fileManager: FileManager = .default) {
        self.baseURL = baseURL
        self.fm = fileManager
    }

    /// `<Application Support>/MinisFileGuard/Trash` — inside the app sandbox.
    static func defaultBaseURL() -> URL {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return support
            .appendingPathComponent("MinisFileGuard", isDirectory: true)
            .appendingPathComponent("Trash", isDirectory: true)
    }

    // MARK: Path hygiene (pure)

    /// Absolute, no NUL, no ".." component. Used for original paths before
    /// anything is created on disk.
    static func isSafeAbsolute(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains("..")
    }

    static func isSafeItemID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { s in
            (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) ||
            (s.value >= 48 && s.value <= 57) || s.value == 45
        }
    }

    private static func resolveRealPath(_ path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buf) != nil else { return nil }
        return String(cString: buf)
    }

    // MARK: Manifest (lock held)

    private func loadManifest() throws -> [FileGuardTrashItem] {
        guard fm.fileExists(atPath: manifestURL.path) else { return [] }
        let data: Data
        do { data = try Data(contentsOf: manifestURL) } catch { throw FileGuardTrashError.ioFailure }
        if data.isEmpty { return [] }
        do { return try JSONDecoder().decode([FileGuardTrashItem].self, from: data) }
        catch { throw FileGuardTrashError.ioFailure }
    }

    private func saveManifest(_ items: [FileGuardTrashItem]) throws {
        if failManifestSaveForTesting {
            failManifestSaveForTesting = false
            throw FileGuardTrashError.ioFailure
        }
        try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(items)
        try data.write(to: manifestURL, options: .atomic)
    }

    // MARK: Save (called before the allowed syscall)

    /// Save the pre-change state of `hostPath`. Returns the new entry, or nil
    /// when there is nothing recoverable to keep (plain fakefs path with no
    /// host path, special file, or a directory the syscall will refuse to
    /// remove anyway). Throws when a copy/manifest write FAILED: the caller
    /// must then refuse the operation (fail closed).
    /// `limits` evicts the oldest OTHER items after the new one is saved (the
    /// item just saved is always kept). `allowedRoot` is recorded on the item
    /// so a per-session workspace host root can later be used for restore.
    @discardableResult
    func stash(guestPath: String, hostPath: String, operation: FileGuardOperation,
               now: Date = Date(), limits: FileGuardTrashLimits = .standard,
               allowedRoot: String? = nil) throws -> FileGuardTrashItem? {
        lock.lock()
        defer { lock.unlock() }
        if hostPath.isEmpty { return nil }
        guard Self.isSafeAbsolute(hostPath), Self.isSafeAbsolute(guestPath) else {
            throw FileGuardTrashError.invalidPath
        }
        var st = stat()
        guard lstat(hostPath, &st) == 0 else { throw FileGuardTrashError.notFound }
        let mode = st.st_mode & S_IFMT
        var kind: FileGuardTrashKind
        var savedHostPath = hostPath
        var linkTarget: String? = nil
        var followed = false

        if operation.isWrite {
            // Writes follow symlinks: the bytes that change are the target's.
            var target = hostPath
            if mode == S_IFLNK {
                guard let resolved = Self.resolveRealPath(hostPath) else {
                    throw FileGuardTrashError.ioFailure
                }
                target = resolved
                followed = true
            }
            var tst = stat()
            guard stat(target, &tst) == 0 else { throw FileGuardTrashError.ioFailure }
            guard (tst.st_mode & S_IFMT) == S_IFREG else { throw FileGuardTrashError.unsupportedType }
            kind = .file
            savedHostPath = target
        } else {
            switch mode {
            case S_IFLNK:
                var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
                let n = readlink(hostPath, &buf, buf.count - 1)
                guard n >= 0 else { throw FileGuardTrashError.ioFailure }
                kind = .symlink
                linkTarget = String(cString: buf)
            case S_IFREG:
                kind = .file
            case S_IFDIR:
                // unlink(2) on a directory fails EISDIR: save nothing.
                if operation == .unlink { return nil }
                // rmdir / rename-onto-directory only succeed on an EMPTY
                // directory; a non-empty one will fail, so do not record a
                // ghost entry for it.
                let contents = (try? fm.contentsOfDirectory(atPath: hostPath)) ?? []
                if contents.isEmpty == false { return nil }
                kind = .directory
            default:
                // Sockets, FIFOs, device nodes: nothing meaningful to copy.
                return nil
            }
            // rmdir(2) on anything but a directory fails ENOTDIR.
            if operation == .rmdir && kind != .directory { return nil }
        }

        let id = UUID().uuidString
        let itemDir = itemsURL.appendingPathComponent(id, isDirectory: true)
        let payloadURL = itemDir.appendingPathComponent("payload")
        let rootRecord: String? = {
            guard let allowedRoot, Self.isSafeAbsolute(allowedRoot) else { return nil }
            return allowedRoot
        }()
        var madeItemDir = false
        do {
            try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)
            madeItemDir = true
            var payloadSize: Int64 = 0
            if kind == .file {
                try fm.copyItem(at: URL(fileURLWithPath: savedHostPath), to: payloadURL)
                if let attrs = try? fm.attributesOfItem(atPath: payloadURL.path),
                   let n = attrs[.size] as? NSNumber {
                    payloadSize = n.int64Value
                }
            }
            let item = FileGuardTrashItem(
                id: id,
                guestPath: FileGuardPaths.tidy(guestPath),
                hostPath: savedHostPath,
                deletedAt: now.timeIntervalSince1970,
                kind: kind.rawValue,
                isDirectory: kind == .directory,
                symlinkTarget: linkTarget,
                followedSymlink: followed,
                operation: operation.rawValue,
                size: payloadSize,
                rootHostPath: rootRecord)
            var items = try loadManifest()
            items.append(item)
            let evicted = evictedLocked(&items, keeping: item.id, limits: limits)
            try saveManifest(items)
            // Payload folders of evicted items go after the manifest no longer
            // references them; a failed cleanup only leaves an orphan that
            // empty() sweeps.
            for old in evicted {
                guard Self.isSafeItemID(old.id) else { continue }
                try? fm.removeItem(at: itemsURL.appendingPathComponent(old.id, isDirectory: true))
            }
            return item
        } catch {
            if madeItemDir { try? fm.removeItem(at: itemDir) }
            throw ((error as? FileGuardTrashError) ?? FileGuardTrashError.ioFailure)
        }
    }

    // MARK: Limits (lock held)

    private func payloadURL(for id: String) -> URL {
        itemsURL
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("payload")
    }

    private func storedBytesLocked(_ item: FileGuardTrashItem) -> Int64 {
        guard Self.isSafeItemID(item.id) else { return 0 }
        if item.kind == FileGuardTrashKind.file.rawValue {
            if let size = item.size, size >= 0 { return size }
            if let attrs = try? fm.attributesOfItem(atPath: payloadURL(for: item.id).path),
               let n = attrs[.size] as? NSNumber {
                return n.int64Value
            }
            return 0
        }
        if item.kind == FileGuardTrashKind.directory.rawValue {
            // R19.4 / empty-directory entries have no payload. A payload-backed
            // directory is a whole-tree snapshot; count the tree's file bytes.
            let payload = payloadURL(for: item.id)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: payload.path, isDirectory: &isDir), isDir.boolValue else { return 0 }
            return Self.treeStats(at: payload, fileManager: fm).bytes
        }
        return 0
    }

    /// Regular-file bytes and entry count under a directory (used for
    /// whole-tree payload accounting and post-copy verification).
    private static func treeStats(at url: URL, fileManager: FileManager) -> (entries: Int, bytes: Int64) {
        guard let enumerator = fileManager.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) else {
            return (0, 0)
        }
        var entries = 0
        var bytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            entries += 1
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true, let size = values.fileSize {
                bytes += Int64(size)
            }
        }
        return (entries, bytes)
    }

    /// Evict oldest items (never `keepID`) until both limits hold. The kept
    /// item may exceed `maxBytes` on its own; older items are dropped first.
    private func evictedLocked(_ items: inout [FileGuardTrashItem], keeping keepID: String?,
                               limits: FileGuardTrashLimits) -> [FileGuardTrashItem] {
        let maxItems = max(1, limits.maxItems)
        let maxBytes = max(0, limits.maxBytes)
        var total = items.reduce(Int64(0)) { $0 + storedBytesLocked($1) }
        var evicted: [FileGuardTrashItem] = []
        while items.count > maxItems || total > maxBytes {
            guard let victim = items.filter({ $0.id != keepID })
                .min(by: { $0.deletedAt < $1.deletedAt }) else { break }
            total -= storedBytesLocked(victim)
            items.removeAll { $0.id == victim.id }
            evicted.append(victim)
        }
        return evicted
    }

    /// Apply changed limits immediately (the Settings pickers call this after
    /// writing the defaults). Returns how many oldest items were evicted.
    @discardableResult
    func enforceLimits(_ limits: FileGuardTrashLimits) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard var items = try? loadManifest() else { return 0 }
        let evicted = evictedLocked(&items, keeping: nil, limits: limits)
        guard evicted.isEmpty == false else { return 0 }
        guard (try? saveManifest(items)) != nil else { return 0 }
        for old in evicted {
            guard Self.isSafeItemID(old.id) else { continue }
            try? fm.removeItem(at: itemsURL.appendingPathComponent(old.id, isDirectory: true))
        }
        return evicted.count
    }

    /// False when a manifest file exists but cannot be decoded (a damaged or
    /// future-version trash). The UI uses it to offer Empty (which resets it);
    /// stash keeps failing closed on it regardless.
    func manifestIsReadable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (try? loadManifest()) != nil
    }

    // MARK: Inspect

    /// Newest first. A corrupt manifest reads as empty for display only.
    func list() -> [FileGuardTrashItem] {
        lock.lock()
        defer { lock.unlock() }
        return ((try? loadManifest()) ?? []).sorted { $0.deletedAt > $1.deletedAt }
    }

    /// Item count and the bytes held in file payloads.
    func statistics() -> (count: Int, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let items = (try? loadManifest()) ?? []
        let bytes = items.reduce(Int64(0)) { $0 + storedBytesLocked($1) }
        return (items.count, bytes)
    }

    /// [R19.6] Actual usage measured against `limits` (manifest read once).
    /// `isOverLimit` is the explicit signal for a kept single oversized copy.
    func usage(limits: FileGuardTrashLimits) -> FileGuardTrashUsage {
        lock.lock()
        defer { lock.unlock() }
        let items = (try? loadManifest()) ?? []
        let bytes = items.reduce(Int64(0)) { $0 + storedBytesLocked($1) }
        return FileGuardTrashUsage(count: items.count, bytes: bytes, limits: limits)
    }

    // MARK: Restore

    /// Put one saved item back where it came from. `allowedRoots` are the
    /// host paths of the currently protected folders (the caller's table);
    /// the destination must lie strictly inside one of them, every ".." is
    /// rejected, and an existing destination is never overwritten. Parent
    /// folders removed with the item are re-created inside that root.
    ///
    /// [R19.6] Transactional: the payload is verified and the COMPLETE result
    /// (file, symlink, empty directory, or a whole directory tree when the
    /// item carries a tree payload) is staged in a private sibling of the
    /// destination first, verified, then published with one same-directory
    /// `rename(2)`. On any failure the staged copy and every parent folder
    /// this call created are removed again (empty folders only), so no
    /// half-restored tree is left behind. The manifest is updated only after
    /// the payload is in place; if that write fails the publish is renamed
    /// back and rolled back, leaving the item in the trash.
    @discardableResult
    func restore(id: String, allowedRoots: [String]) throws -> FileGuardTrashItem {
        lock.lock()
        defer { lock.unlock() }
        guard Self.isSafeItemID(id) else { throw FileGuardTrashError.invalidPath }
        var items: [FileGuardTrashItem]
        do { items = try loadManifest() } catch { throw FileGuardTrashError.ioFailure }
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            throw FileGuardTrashError.notFound
        }
        let item = items[idx]
        guard Self.isSafeItemID(item.id), Self.isSafeAbsolute(item.hostPath) else {
            throw FileGuardTrashError.invalidPath
        }
        var canonicalRoots: [String] = []
        for root in allowedRoots {
            guard Self.isSafeAbsolute(root),
                  let canonical = FileGuardPaths.canonicalAllowingMissing(root) else { continue }
            canonicalRoots.append(canonical)
        }
        guard let dest = FileGuardPaths.canonicalAllowingMissing(item.hostPath) else {
            throw FileGuardTrashError.invalidPath
        }
        let allowed = canonicalRoots.contains { root in
            dest != root && FileGuardPaths.isInside(dest, root)
        }
        guard allowed else { throw FileGuardTrashError.destinationOutsideProtectedFolder }
        // Refuse to overwrite anything already there, including a dangling
        // symlink (for which fileExists alone would answer false).
        var existing = stat()
        if lstat(item.hostPath, &existing) == 0 {
            throw FileGuardTrashError.destinationExists
        }

        let itemDir = itemsURL.appendingPathComponent(item.id, isDirectory: true)
        let payloadURL = itemDir.appendingPathComponent("payload")
        let kind = FileGuardTrashKind(rawValue: item.kind) ?? .file
        let destURL = URL(fileURLWithPath: item.hostPath)
        let parentURL = destURL.deletingLastPathComponent()
        let stageURL = parentURL.appendingPathComponent(
            ".fileguard-restore-\(item.id)-\(UUID().uuidString.prefix(8))")
        var createdParents: [URL] = []
        var committed = false
        do {
            try verifyPayload(payloadURL: payloadURL, kind: kind, item: item)
            try createParents(of: destURL, created: &createdParents)
            switch kind {
            case .file:
                try fm.copyItem(at: payloadURL, to: stageURL)
            case .symlink:
                guard let target = item.symlinkTarget, target.isEmpty == false else {
                    throw FileGuardTrashError.missingPayload
                }
                try fm.createSymbolicLink(atPath: stageURL.path, withDestinationPath: target)
            case .directory:
                var pst = stat()
                if lstat(payloadURL.path, &pst) == 0 {
                    try fm.copyItem(at: payloadURL, to: stageURL)
                } else {
                    try fm.createDirectory(at: stageURL, withIntermediateDirectories: false)
                }
            }
            try verifyStaged(stageURL, kind: kind, item: item, payloadURL: payloadURL)
            var now = stat()
            if lstat(item.hostPath, &now) == 0 { throw FileGuardTrashError.destinationExists }
            guard rename(stageURL.path, destURL.path) == 0 else {
                throw FileGuardTrashError.destinationExists
            }
            committed = true
            items.remove(at: idx)
            do {
                try saveManifest(items)
            } catch {
                // Move the published copy back to the staging name so the
                // unified rollback below removes it and the created parents.
                _ = rename(destURL.path, stageURL.path)
                committed = false
                throw FileGuardTrashError.ioFailure
            }
        } catch let error as FileGuardTrashError {
            if !committed { rollbackRestore(stageURL: stageURL, createdParents: &createdParents) }
            throw error
        } catch {
            if !committed { rollbackRestore(stageURL: stageURL, createdParents: &createdParents) }
            throw FileGuardTrashError.ioFailure
        }
        // Committed: the item's payload folder is no longer referenced.
        try? fm.removeItem(at: itemDir)
        return item
    }

    /// [R19.6] Check the saved payload before staging or creating anything.
    private func verifyPayload(payloadURL: URL, kind: FileGuardTrashKind, item: FileGuardTrashItem) throws {
        var st = stat()
        switch kind {
        case .file:
            guard lstat(payloadURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw FileGuardTrashError.missingPayload
            }
            if let expected = item.size, expected >= 0, Int64(st.st_size) != expected {
                throw FileGuardTrashError.corruptPayload
            }
        case .symlink:
            guard let target = item.symlinkTarget, target.isEmpty == false else {
                throw FileGuardTrashError.missingPayload
            }
        case .directory:
            if lstat(payloadURL.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else { throw FileGuardTrashError.corruptPayload }
            }
        }
    }

    /// [R19.6] Verify the staged copy completely before it is published.
    private func verifyStaged(_ url: URL, kind: FileGuardTrashKind, item: FileGuardTrashItem,
                              payloadURL: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw FileGuardTrashError.ioFailure }
        let mode = st.st_mode & S_IFMT
        switch kind {
        case .file:
            guard mode == S_IFREG else { throw FileGuardTrashError.corruptPayload }
            if let expected = item.size, expected >= 0, Int64(st.st_size) != expected {
                throw FileGuardTrashError.corruptPayload
            }
        case .symlink:
            guard mode == S_IFLNK, let target = item.symlinkTarget else {
                throw FileGuardTrashError.corruptPayload
            }
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            let n = readlink(url.path, &buf, buf.count - 1)
            guard n >= 0, String(cString: buf) == target else { throw FileGuardTrashError.corruptPayload }
        case .directory:
            guard mode == S_IFDIR else { throw FileGuardTrashError.corruptPayload }
            var pst = stat()
            if lstat(payloadURL.path, &pst) == 0, (pst.st_mode & S_IFMT) == S_IFDIR {
                let expected = Self.treeStats(at: payloadURL, fileManager: fm)
                let actual = Self.treeStats(at: url, fileManager: fm)
                guard expected.entries == actual.entries, expected.bytes == actual.bytes else {
                    throw FileGuardTrashError.corruptPayload
                }
            }
        }
    }

    /// [R19.6] Create the missing parent folders of `dest`, recording each
    /// folder this call created (in creation order). An existing non-directory
    /// or dangling symlink along the way is an error.
    private func createParents(of dest: URL, created: inout [URL]) throws {
        var missing: [URL] = []
        var cursor = dest.deletingLastPathComponent()
        while true {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cursor.path, isDirectory: &isDir) {
                guard isDir.boolValue else { throw FileGuardTrashError.ioFailure }
                break
            }
            var st = stat()
            if lstat(cursor.path, &st) == 0 { throw FileGuardTrashError.ioFailure }
            missing.append(cursor)
            let up = cursor.deletingLastPathComponent()
            if up.path == cursor.path { break }
            cursor = up
        }
        for dir in missing.reversed() {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                created.append(dir)
            } catch {
                throw FileGuardTrashError.ioFailure
            }
        }
    }

    /// [R19.6] Remove the private staging copy (if it was created) and only
    /// the parent folders this restore created, and only while they are empty
    /// (`rmdir(2)` refuses non-empty folders, so other files are never lost).
    private func rollbackRestore(stageURL: URL, createdParents: inout [URL]) {
        try? fm.removeItem(at: stageURL)
        for dir in createdParents.reversed() {
            _ = rmdir(dir.path)
        }
        createdParents.removeAll()
    }

    // MARK: Empty

    /// Permanently remove everything in the trash (and only the trash).
    @discardableResult
    func empty() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let items = (try? loadManifest()) ?? []
        if fm.fileExists(atPath: itemsURL.path) {
            let children = (try? fm.contentsOfDirectory(at: itemsURL,
                                                        includingPropertiesForKeys: nil)) ?? []
            for child in children {
                do { try fm.removeItem(at: child) } catch { throw FileGuardTrashError.ioFailure }
            }
        }
        do { try saveManifest([]) } catch { throw FileGuardTrashError.ioFailure }
        return items.count
    }
}
