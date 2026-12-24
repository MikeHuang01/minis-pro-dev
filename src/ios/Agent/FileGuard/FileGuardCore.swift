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
}

// MARK: - What is being removed

enum FileGuardOperation: Int {
    case unlink = 1
    case rmdir = 2
    /// A rename onto an existing destination.
    case replace = 3
    /// [R19.4] open(2) for writing (O_WRONLY/O_RDWR/O_TRUNC/O_APPEND) on an
    /// existing regular file — `> file`, `cp over`, `dd of=`, `open('w')`.
    case overwrite = 4
    /// [R19.4] truncate(2)/truncate64(2) on an existing regular file.
    case truncate = 5

    var isDelete: Bool { self == .unlink || self == .rmdir }
    /// An in-place content change rather than a removal of the directory entry.
    var isWrite: Bool { self == .overwrite || self == .truncate }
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
/// Result of scanning one shell command line.
struct FileGuardShellScan {
    /// Paths under a protected folder the command would delete/replace.
    var protectedTargets: [String] = []
    /// The folder each target was filed under ("/var/minis/shared", …).
    var folder: String?
    var operation: FileGuardOperation = .unlink

    var isEmpty: Bool { protectedTargets.isEmpty }
}

enum FileGuardShellPrecheck {
    /// Split a command line into simple commands on `;`, `&&`, `||`, `|`, and
    /// newlines — enough to find the command word of each segment. Quoting is
    /// respected so `echo "a;b"` stays one segment.
    static func segments(_ command: String) -> [[String]] {
        var out: [[String]] = []
        var current: [String] = []
        var word = ""
        var inSingle = false
        var inDouble = false
        var i = command.startIndex

        func flushWord() {
            if !word.isEmpty { current.append(word); word = "" }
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
                if c == "'" { inSingle = false } else { word.append(c) }
                i = nextIndex
            } else if inDouble {
                if c == "\"" { inDouble = false } else { word.append(c) }
                i = nextIndex
            } else if c == "'" {
                inSingle = true
                i = nextIndex
            } else if c == "\"" {
                inDouble = true
                i = nextIndex
            } else if c == "\\" {
                if let next {
                    word.append(next)
                    i = command.index(after: nextIndex)
                } else {
                    i = nextIndex
                }
            } else if c == "#" && word.isEmpty {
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
                word.append(c)
                i = nextIndex
            }
        }
        flushSegment()
        return out
    }

    /// Skip a leading `VAR=value` / `sudo` / `env` prefix to find the command
    /// word and its arguments.
    static func commandWord(_ segment: [String]) -> (word: String, args: [String])? {
        var idx = 0
        while idx < segment.count {
            let w = segment[idx]
            if w.contains("=") && !w.hasPrefix("-") { idx += 1; continue }         // VAR=value
            if w == "sudo" || w == "command" || w == "builtin" || w == "exec" ||
                w == "nohup" || w == "time" || w == "env" { idx += 1; continue }
            break
        }
        guard idx < segment.count else { return nil }
        let word = (segment[idx] as NSString).lastPathComponent
        return (word, Array(segment[(idx + 1)...]))
    }

    /// Scan a command for literal delete/replace forms targeting a protected
    /// folder. `config` is the guard's current table.
    static func scan(command: String, config: FileGuardConfiguration,
                     cwd: String = "/var/minis") -> FileGuardShellScan {
        var result = FileGuardShellScan()
        for segment in segments(command) {
            guard let (word, args) = commandWord(segment) else { continue }
            let targets: [String]
            let op: FileGuardOperation
            switch word {
            case "rm":
                targets = args.filter { !$0.hasPrefix("-") }
                op = .unlink
            case "rmdir":
                targets = args.filter { !$0.hasPrefix("-") }
                op = .rmdir
            case "mv":
                // "mv onto an existing file": the destination is the LAST
                // non-flag argument. Only the destination can replace a file.
                let positional = args.filter { !$0.hasPrefix("-") }
                guard positional.count >= 2 else { continue }
                targets = [positional[positional.count - 1]]
                op = .replace
            case "unlink":
                targets = args.filter { !$0.hasPrefix("-") }
                op = .unlink
            default:
                continue
            }
            for raw in targets {
                // Resolve relative to the shell's usual cwd, and skip anything
                // with a variable/glob/command substitution (cannot be known).
                if raw.contains("$") || raw.contains("*") || raw.contains("?") ||
                    raw.contains("`") || raw.contains("~") { continue }
                let full = raw.hasPrefix("/") ? raw : cwd + "/" + raw
                let guest = FileGuardPaths.tidy(full)
                let placement = FileGuardClassifier.place(
                    canonicalGuest: FileGuardPaths.canonical(guest, resolve: FileGuardPaths.realDirectory),
                    written: guest, config: config)
                guard placement.isProtected, let root = placement.keyRoot else { continue }
                if FileGuardExclusions.isGitInternal(placement.relativePath, op) { continue }
                if root.id.isWorkspace, FileGuardExclusions.isExcluded(placement.relativePath) { continue }
                if !result.protectedTargets.contains(guest) {
                    result.protectedTargets.append(guest)
                }
                result.folder = root.guestPath
                result.operation = op
            }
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

/// One recoverable item. Stored in `<base>/manifest.json`; a file's bytes live
/// in `<base>/items/<id>/payload`. `id` is a UUID minted by the store and is
/// the ONLY manifest field ever used to build a path inside the trash.
struct FileGuardTrashItem: Codable, Equatable {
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
}

enum FileGuardTrashError: Error, Equatable {
    case invalidPath
    case notFound
    case unsupportedType
    case destinationOutsideProtectedFolder
    case destinationExists
    case missingPayload
    case ioFailure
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
    @discardableResult
    func stash(guestPath: String, hostPath: String, operation: FileGuardOperation,
               now: Date = Date()) throws -> FileGuardTrashItem? {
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
        let item = FileGuardTrashItem(
            id: id,
            guestPath: FileGuardPaths.tidy(guestPath),
            hostPath: savedHostPath,
            deletedAt: now.timeIntervalSince1970,
            kind: kind.rawValue,
            isDirectory: kind == .directory,
            symlinkTarget: linkTarget,
            followedSymlink: followed,
            operation: operation.rawValue)
        var madeItemDir = false
        do {
            try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)
            madeItemDir = true
            if kind == .file {
                try fm.copyItem(at: URL(fileURLWithPath: savedHostPath), to: payloadURL)
            }
            var items = try loadManifest()
            items.append(item)
            try saveManifest(items)
            return item
        } catch {
            if madeItemDir { try? fm.removeItem(at: itemDir) }
            throw ((error as? FileGuardTrashError) ?? FileGuardTrashError.ioFailure)
        }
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
        var bytes: Int64 = 0
        for item in items where item.kind == FileGuardTrashKind.file.rawValue {
            let payload = itemsURL
                .appendingPathComponent(item.id, isDirectory: true)
                .appendingPathComponent("payload")
            if let attrs = try? fm.attributesOfItem(atPath: payload.path),
               let size = attrs[.size] as? NSNumber {
                bytes += size.int64Value
            }
        }
        return (items.count, bytes)
    }

    // MARK: Restore

    /// Put one saved item back where it came from. `allowedRoots` are the
    /// host paths of the currently protected folders (the caller's table);
    /// the destination must lie strictly inside one of them, every ".." is
    /// rejected, and an existing destination is never overwritten. Parent
    /// folders removed with the item are re-created inside that root.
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
        let destURL = URL(fileURLWithPath: item.hostPath)
        let kind = FileGuardTrashKind(rawValue: item.kind) ?? .file
        var created: URL?
        do {
            try fm.createDirectory(at: destURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            switch kind {
            case .file:
                guard fm.fileExists(atPath: payloadURL.path) else {
                    throw FileGuardTrashError.missingPayload
                }
                try fm.copyItem(at: payloadURL, to: destURL)
                created = destURL
            case .symlink:
                guard let target = item.symlinkTarget, target.isEmpty == false else {
                    throw FileGuardTrashError.missingPayload
                }
                try fm.createSymbolicLink(atPath: item.hostPath, withDestinationPath: target)
                created = destURL
            case .directory:
                try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                created = destURL
            }
            items.remove(at: idx)
            do {
                try saveManifest(items)
            } catch {
                if let created { try? fm.removeItem(at: created) }
                throw FileGuardTrashError.ioFailure
            }
            try? fm.removeItem(at: itemDir)
            return item
        } catch let error as FileGuardTrashError {
            throw error
        } catch {
            throw FileGuardTrashError.ioFailure
        }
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
