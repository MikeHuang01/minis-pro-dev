//
//  FileDeletionGuard.swift
//  MinisApp
//
//  [FEAT-minis-fileguard] The runtime half of Settings › Storage › File
//  Deletion Protection: the settings table, the C-hook evaluation the iSH
//  file-system layer calls before it deletes anything, the blocking wait for
//  the user's answer, the per-command decision cache ("one question per
//  command and folder"), and the audit log.
//
//  Why the enforcement is here and not in a command parser
//  ------------------------------------------------------
//  `shell_execute` takes arbitrary shell. A command can delete through `rm`,
//  `rmdir`, `mv`, Python's `os.unlink`, `git clean`, a compiled helper — text
//  scanning cannot see through variables, aliases, `find -exec`, heredocs or
//  `$(…)`. Minis Bot therefore enforces at the file-system layer: the iSH
//  fork calls a host hook (fakefs_set_file_guard_hook, deps/ish/fs/fake.c)
//  immediately before unlink / rmdir / rename-onto-existing[/R19.4] a
//  write-intent open or truncate of an existing regular file, on the guest
//  thread, and blocks that thread until this file answers. A refusal returns
//  EPERM to the guest, so the command really fails and nothing was changed.
//
//  Recovery Trash ([R19.4])
//  ------------------------
//  Once the user allowed an operation on a protected folder, `commitAllowed`
//  saves the pre-change state to FileGuardTrashStore BEFORE returning true to
//  fakefs (so for `> file` it is the old contents). If the copy cannot be
//  saved the operation is refused instead (fail closed). Only paths that the
//  fakefs hook resolved to a host path (bind mounts + the per-session
//  path-translate hook, i.e. shared/memory/skills/mcp-servers/external
//  folders/workspace) can be copied; a plain virtual fakefs path is still
//  guarded but not recoverable. Trash can be switched off with
//  `files.trash.enabled` = false.
//
//  Threading contract (the reason this file is not an actor)
//  --------------------------------------------------------
//  The hook runs on an iSH worker thread with no run loop and no Swift
//  concurrency executor. It must block that thread synchronously while the
//  main thread presents a UIAlertController. So: a plain `NSLock`-protected
//  state machine + `DispatchSemaphore`, exactly like the Android/iOS original
//  (FileGuardCenter). The prompt itself is dispatched to the main queue; the
//  guest thread waits in short slices so it can abandon the wait as soon as
//  its command is cancelled or the app leaves the foreground.
//

import Foundation
import UIKit

let fileGuardLog = AppLogger(category: "FileGuard")

/// One question to put to the user, resolved when they answer.
struct FileGuardPrompt {
    let id: String
    /// "Shared", "Memory & Soul", the mount's own name, …
    let folderName: String
    /// "/var/minis/shared" or "/var/minis/mounts/Obsidian".
    let folderGuestPath: String
    /// The paths waiting, as the guest names them (first few).
    let samplePaths: [String]
    /// How many deletes are waiting on this answer so far.
    let waitingCount: Int
    /// Other questions queued behind this one.
    let othersWaiting: Int
    let operation: FileGuardOperation
    /// The chat that issued the command (nil for the interactive terminal).
    let sessionId: String?
    /// True when the command can be stopped from the dialog.
    let canStopCommand: Bool
    /// False when the app is not truly foreground: the dialog cannot be shown.
    let canAsk: Bool
    /// [R19.6] True when the shell pre-check could not statically resolve the
    /// write/delete target (variable, substitution, glob near a protected
    /// folder): the dialog then says the target cannot be checked beforehand.
    var uncertain: Bool = false
}

/// The answer the user gave (or the runtime decided on their behalf).
enum FileGuardVerdict {
    /// Allow this one delete.
    case allowOnce
    /// Allow every later delete of this command in this folder.
    case allowForCommand
    /// Refuse; the syscall returns EPERM and the note names the reason.
    case deny(FileGuardRefusal)
}

/// The installed C hook's view of one delete. Mirrors
/// `fakefs_file_guard_hook_t` (deps/ish/fs/fake.h).
struct FileGuardRequest: Sendable {
    let op: FileGuardOperation
    /// Guest path the operation targets (file, dir, or rename destination).
    let guestPath: String
    /// Resolved host path when the target is under a bind mount, else "".
    let hostPath: String
    let isDirectory: Bool
    let fsContext: UInt64
    let sessionId: String?
    let commandId: String?
}

/// The settings + runtime singleton.
final class FileDeletionGuard: @unchecked Sendable {
    static let shared = FileDeletionGuard()

    // MARK: Dependencies kept injectable for the standalone tests

    /// Reads a Bool setting (UserDefaults in the app).
    var settingsReader: (String, Bool) -> Bool = { key, fallback in
        let defaults = SharedContainerStore.sharedDefaults ?? .standard
        if defaults.object(forKey: key) == nil { return fallback }
        return defaults.bool(forKey: key)
    }
    /// Current external mounts, as (id, name, guest path, host path, writable).
    var mountsProvider: () -> [FileGuardMount] = { FileGuardMount.current() }
    /// True when the app can put a dialog on screen right now.
    var canAskProvider: () -> Bool = {
        if Thread.isMainThread {
            return UIApplication.shared.applicationState == .active
        }
        var active = false
        DispatchQueue.main.sync { active = UIApplication.shared.applicationState == .active }
        return active
    }
    /// True when a command has finished / been stopped.
    var commandOverProvider: (String?) -> Bool = { _ in false }
    /// Uptime clock in seconds (monotonic).
    var uptime: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// [R19.4] Recoverable trash (injectable for tests; shared by default).
    var trashStore: FileGuardTrashStore = FileGuardTrashStore.shared
    /// [R19.5] Reads an Int setting (trash capacity limits).
    var intSettingsReader: (String, Int) -> Int = { key, fallback in
        let defaults = SharedContainerStore.sharedDefaults ?? .standard
        if defaults.object(forKey: key) == nil { return fallback }
        return defaults.integer(forKey: key)
    }

    // MARK: Timing (mirrors the shipped rules)

    /// How long one question stays up once it is the one shown.
    static let answerSeconds = 120.0
    /// How long a question may wait in all, shown or queued.
    static let queuedSeconds = 300.0
    /// How often a waiting thread wakes to check cancellation.
    static let pollSeconds = 0.25
    /// A per-command allow covers later deletes of that command for this long.
    static let allowIdleSeconds = 10.0
    /// A refusal is remembered only this long: long enough to cover the rest of
    /// the `rm -rf` that was refused, short enough that the next attempt asks
    /// again instead of failing with no dialog.
    static let refusalIdleSeconds = 2.0
    /// Three explicit denials for one folder within this window…
    static let denialWindowSeconds = 300.0
    /// …and the next requests are refused without a question.
    static let denialLimit = 3

    // MARK: State (all under `lock`)

    private struct Decision {
        let verdict: FileGuardVerdict
        var touchedAt: Double
    }

    /// A reference type on purpose: several guest threads may join the same
    /// question (an `rm -rf` of many files), so the counters must be shared and
    /// mutable in place. Identity (`===`) marks "this exact question".
    private final class Group {
        let key: Key
        let rootID: FileGuardRootID
        let folderName: String
        let folderGuestPath: String
        let operation: FileGuardOperation
        let canAsk: Bool
        let canStopCommand: Bool
        let sessionId: String?
        let id: String
        var samplePaths: [String] = []
        var waiting = 0
        var total = 0
        var outcome: FileGuardVerdict?
        var shownFor = 0.0
        var queuedFor = 0.0
        var lastTick = 0.0

        init(key: Key, rootID: FileGuardRootID, folderName: String,
             folderGuestPath: String, operation: FileGuardOperation,
             canAsk: Bool, canStopCommand: Bool, sessionId: String?,
             id: String, lastTick: Double) {
            self.key = key
            self.rootID = rootID
            self.folderName = folderName
            self.folderGuestPath = folderGuestPath
            self.operation = operation
            self.canAsk = canAsk
            self.canStopCommand = canStopCommand
            self.sessionId = sessionId
            self.id = id
            self.lastTick = lastTick
        }
    }

    private struct Key: Hashable {
        let folder: String        // FileGuardRootID.key
        let command: String       // command id, or "window:<n>" when none
        let session: String       // "" for the terminal
    }

    private let lock = NSLock()
    private var configuration = FileGuardConfiguration.empty
    private var queue: [Group] = []
    /// Answers for prompts that have already left the queue. Waiters still
    /// blocked on the guest thread read their verdict here; `finishLocked`
    /// removes the group from `queue`, so the group itself is gone by the time
    /// the waiting thread looks again.
    private var finished: [String: FileGuardVerdict] = [:]
    private var decisions: [Key: Decision] = [:]
    private var denials: [String: [Double]] = [:]     // "folder|session" -> times
    private var tallies: [String: FileGuardTally] = [:]  // commandId -> tally
    private var windows: [String: Int] = [:]          // "folder|session" -> index
    private var nextWindow = 1
    private var promptEpoch = 0
    private var hookCalls: UInt64 = 0
    /// The command currently running in a chat, keyed by the chat's fs_context,
    /// so a delete can be filed under the command that caused it ("one
    /// question per command"). Filled by AIChatViewModel around each exec.
    private var fsContextCommands: [UInt64: String] = [:]

    private init() {}

    // MARK: Diagnostics

    /// Count one entry into the C hook (called from FileGuardHook).
    func noteHookCall() {
        lock.lock(); hookCalls &+= 1; lock.unlock()
    }

    /// Total hook entries since launch.
    var hookCallCount: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return hookCalls
    }

    // MARK: Session / command lookup for the hook

    /// The chat a delete belongs to, from the fs_context the guest task group
    /// was stamped with (MinisFsRouter owns that mapping).
    func sessionId(forFsContext fsContext: UInt64) -> String? {
        MinisFsRouter.shared.sid(for: fsContext)
    }

    /// The command a delete belongs to, when known. A shell command runs one
    /// process group per exec; AIChatViewModel registers it before the exec and
    /// clears it afterwards so a delete in that window is filed under it.
    func commandId(forFsContext fsContext: UInt64) -> String? {
        guard fsContext != 0 else { return nil }
        lock.lock(); defer { lock.unlock() }
        return fsContextCommands[fsContext]
    }

    /// Register the command a chat is about to run (nil clears it).
    func setCommand(_ commandId: String?, forFsContext fsContext: UInt64) {
        guard fsContext != 0 else { return }
        lock.lock()
        if let commandId, !commandId.isEmpty {
            fsContextCommands[fsContext] = commandId
        } else {
            fsContextCommands.removeValue(forKey: fsContext)
        }
        lock.unlock()
    }

    // MARK: Configuration

    /// Rebuild the table from the current settings and mount list. Called at
    /// boot and from the Settings page whenever a switch changes.
    func reloadConfiguration() {
        let mounts = mountsProvider()
        var roots: [FileGuardRoot] = []

        func add(_ id: FileGuardRootID, guest: String, host: String?, key: String,
                 defaultOn: Bool) {
            let on = settingsReader(key, defaultOn)
            roots.append(FileGuardRoot(id: id, guestPath: guest, hostPath: host,
                                       isProtected: on))
        }

        add(.shared, guest: "/var/minis/shared", host: AIChatViewModel.minisSharedPersistentDir.path,
            key: FileGuardSettings.sharedKey, defaultOn: true)
        add(.memory, guest: "/var/minis/memory", host: AIChatViewModel.minisMemoryPersistentDir.path,
            key: FileGuardSettings.memoryKey, defaultOn: true)
        add(.skills, guest: "/var/minis/skills", host: AIChatViewModel.minisSkillsPersistentDir.path,
            key: FileGuardSettings.skillsKey, defaultOn: true)
        add(.mcpServers, guest: "/var/minis/mcp-servers", host: AIChatViewModel.minisMcpServersPersistentDir.path,
            key: FileGuardSettings.mcpServersKey, defaultOn: true)

        for mount in mounts where mount.isWritable {
            // Each writable external folder has its own switch, default ON.
            let on = settingsReader(FileGuardSettings.mountKey(mount.id), true)
            roots.append(FileGuardRoot(id: .mount(id: mount.id),
                                       guestPath: mount.guestPath,
                                       hostPath: mount.hostPath,
                                       isProtected: on,
                                       displayName: mount.name))
        }

        let workspaceOn = settingsReader(FileGuardSettings.workspaceKey, false)
        let next = FileGuardConfiguration(roots: roots,
                                          workspaceProtected: workspaceOn,
                                          workspaceGuestPath: AIChatViewModel.minisWorkspaceLinuxDir)

        lock.lock()
        let old = configuration
        configuration = next
        // A question about a folder the user has just unprotected is allowed:
        // they have said, in Settings, that deletes there need no question.
        var changed = false
        if old != next {
            for group in queue where group.outcome == nil {
                let stillProtected: Bool
                if group.rootID.isWorkspace {
                    stillProtected = next.workspaceProtected
                } else {
                    stillProtected = next.roots.contains { $0.id == group.rootID && $0.isProtected }
                }
                if !stillProtected {
                    finishLocked(group, verdict: .allowOnce)
                    changed = true
                }
            }
        }
        lock.unlock()
        if changed { publishCurrentPrompt() }
        fileGuardLog.info("config: \(roots.filter(\.isProtected).count) protected root(s), workspace=\(workspaceOn)")
        // [R19.6] Keep the kernel's hard-link alias index aligned with the
        // protected table (protected host roots + plain-fakefs shadows +
        // known workspace host roots while the workspace switch is on).
        FileGuardBridge.setProtectedRoots(protectedHostRoots(for: next))
    }

    var currentConfiguration: FileGuardConfiguration {
        lock.lock(); defer { lock.unlock() }
        return configuration
    }

    // MARK: The C hook's synchronous evaluation

    /// Called on the iSH worker thread by `FileGuardBridge` before unlink /
    /// rmdir / rename-onto-existing / write-open / truncate, and by the host
    /// file-tool guard. Returns true to allow the operation.
    ///
    /// Blocks while the user is asked. Every failure to get an answer is a
    /// refusal — never a silent delete, never a hang.
    func evaluate(_ request: FileGuardRequest) -> Bool {
        return evaluateVerdict(request) != 2
    }

    /// [R19.5] The same evaluation, exposing the verdict the C layer needs to
    /// decide whether a newly opened fd is already settled:
    ///   0 = allowed, NOT a protected target (or nothing to protect yet)
    ///   1 = allowed as a protected target (user allowed; recovery copy saved)
    ///   2 = refused (denied / timeout / interrupted / trash copy failed)
    /// Must be called OFF the main thread when a question may be shown.
    func evaluateVerdict(_ request: FileGuardRequest) -> Int32 {
        let config: FileGuardConfiguration
        lock.lock()
        config = configuration
        lock.unlock()

        // 1. Is it in a protected folder at all? This is the hot path: most
        //    deletes in the guest are under /usr, /tmp, /root and never reach
        //    here (the C side filters to /var/minis before calling us), but a
        //    delete under /var/minis that is not protected must be fast too.
        //    [R19.5] Both the guest and the host spelling are tried: a host
        //    file-tool write and a rechecked fd may only know the host path.
        let placement = FileGuardClassifier.placeForHostChange(
            guestPath: request.guestPath, hostPath: request.hostPath, config: config)
        guard placement.isProtected, let root = placement.keyRoot else { return 0 }

        // 2. What is never asked about.
        //    Nothing is there: nothing can be lost, and the kernel will answer
        //    "no such file" itself (git unlinks files that may not exist).
        if !pathExists(request) { return 0 }
        if FileGuardExclusions.isGitInternal(placement.relativePath, request.op) { return 0 }
        if root.id.isWorkspace, FileGuardExclusions.isExcluded(placement.relativePath) { return 0 }

        // 3. Ask (or reuse this command's answer).
        let sessionKey = request.sessionId ?? ""
        // The workspace is one global switch, but its questions must not be
        // shared across chats: identify it per session (from the path if the
        // fs_context is unknown, else the asking chat). Every other folder keeps
        // its static identity.
        let folderKey = root.id.isWorkspace ? "workspace:\(sessionKey)" : root.id.key
        let key = Key(folder: folderKey, command: commandKeyLocked(request, folderKey, sessionKey), session: sessionKey)
        let verdict = decide(request: request, root: root, placement: placement,
                             key: key, sessionKey: sessionKey)
        switch verdict {
        case .allowOnce, .allowForCommand:
            // Record the protected host root for restore. For static roots it
            // is in the table; for a hook-routed per-session workspace it is
            // `<minisBase>/<sid>/workspace`; for a plain-fakefs shadow the
            // guest-relative tail is dropped from the real host path.
            let rootHost = recordedRootHost(for: request, root: root, placement: placement)
            return commitAllowed(request, root: root, commandKey: key.command, rootHost: rootHost) ? 1 : 2
        case .deny:
            return 2
        }
    }

    /// [R19.4] The operation has been allowed. Save a recovery copy of what it
    /// is about to remove/overwrite before the guest syscall runs. Any failure
    /// to save that copy keeps the original: the caller gets `false` (EPERM).
    /// The copy is host-side Foundation file I/O — it never re-enters fakefs,
    /// so there is no recursion into the hook.
    private func commitAllowed(_ request: FileGuardRequest, root: FileGuardRoot,
                               commandKey: String, rootHost: String? = nil) -> Bool {
        // A plain virtual fakefs path has no host path to copy; keep the
        // existing allow-only behaviour there.
        guard !request.hostPath.isEmpty else { return true }
        let enabled = settingsReader(FileGuardSettings.trashEnabledKey, true)
        guard enabled else { return true }
        do {
            let maxBytes = intSettingsReader(FileGuardSettings.trashMaxBytesKey,
                                             Int(FileGuardSettings.defaultTrashMaxBytes))
            let maxItems = intSettingsReader(FileGuardSettings.trashMaxItemsKey,
                                             FileGuardSettings.defaultTrashMaxItems)
            let limits = FileGuardSettings.trashLimits(maxBytes: Int64(maxBytes), maxItems: maxItems)
            let item = try trashStore.stash(guestPath: request.guestPath,
                                            hostPath: request.hostPath,
                                            operation: request.op,
                                            limits: limits,
                                            allowedRoot: rootHost)
            // [R19.6] A single copy larger than maxBytes is kept (the allowed
            // change must stay recoverable) and every other item was evicted;
            // say so in the log instead of exceeding the cap silently.
            if let item {
                let usage = trashStore.usage(limits: limits)
                if usage.isOverLimit {
                    let sizeText = item.size.map { "\($0) bytes" } ?? "unknown size"
                    fileGuardLog.warning(
                        "recovery copy for \(item.guestPath) (\(sizeText)) exceeds the trash limits "
                        + "(\(limits.maxBytes) bytes / \(limits.maxItems) items); it was kept and older copies were evicted — "
                        + "Recovery Trash now uses \(usage.bytes) bytes and \(usage.count) item(s), "
                        + "over the size limit by \(usage.overLimitBytes) byte(s)")
                }
            }
            return true
        } catch {
            lock.lock()
            recordRefusalLocked(command: commandKey, folder: root.guestPath, why: .trashFailed)
            lock.unlock()
            fileGuardLog.warning("recovery copy failed — kept original in \(root.guestPath): \(String(describing: error))")
            return false
        }
    }

    // MARK: Recovery Trash API

    /// Restore one saved item to its original place. Destinations are limited
    /// to `allowedRoots`. Default: `FileGuardRestorePolicy.allowedRoots` — the
    /// host paths of the current protected roots, their plain-fakefs shadows,
    /// plus the workspace host root while the workspace switch is on. For a
    /// workspace item that root comes from the recorded `rootHostPath`, the
    /// item's own host path (legacy R19.4 entries) or the guest prefix mapped
    /// to `<minisBase>/<sid>/workspace`; every candidate is still validated by
    /// `placeForHostChange` and the store's canonical containment check.
    @discardableResult
    func restoreTrashItem(id: String, allowedRoots: [String]? = nil) throws -> FileGuardTrashItem {
        if let allowedRoots {
            return try trashStore.restore(id: id, allowedRoots: allowedRoots)
        }
        guard let item = trashStore.list().first(where: { $0.id == id }) else {
            // Let the store report invalidPath / notFound / ioFailure exactly.
            return try trashStore.restore(id: id, allowedRoots: [])
        }
        let config = currentConfiguration
        let roots = FileGuardRestorePolicy.allowedRoots(
            item: item, config: config,
            minisBase: AIChatViewModel.minisPersistentBase.path,
            rootfsDataPath: RootfsManager.shared.dataPath.path)
        return try trashStore.restore(id: id, allowedRoots: roots)
    }

    /// Items currently kept in the Recovery Trash (newest first).
    func trashItems() -> [FileGuardTrashItem] { trashStore.list() }

    /// [R19.5] Host-side (FileManager) write guard for the file tools. Call
    /// this BEFORE a tool overwrites/appends/edits an existing file. Returns
    /// nil when the write may proceed; on refusal returns the text to show the
    /// model and the caller must not touch the file.
    ///
    /// - New targets (lstat fails) and directories are left to the tool: a
    ///   brand-new file has no existing content to protect or copy.
    /// - The blocking `evaluate` runs on a background queue, so the main actor
    ///   (this is awaited from the tool handler) stays free to present the
    ///   confirmation alert. Each call gets its own command id: one tool call
    ///   is one question.
    /// - A user Allow runs the same `commitAllowed`: the original bytes are
    ///   copied to Recovery Trash before this returns nil.
    func guardHostToolWrite(guestPath: String, hostPath: String,
                            operation: FileGuardOperation, sessionId: String?) async -> String? {
        var st = stat()
        guard !hostPath.isEmpty, lstat(hostPath, &st) == 0 else { return nil }
        if (st.st_mode & S_IFMT) == S_IFDIR { return nil }
        let commandId = "filetool:\(UUID().uuidString)"
        let request = FileGuardRequest(op: operation, guestPath: guestPath, hostPath: hostPath,
                                       isDirectory: false, fsContext: 0, sessionId: sessionId,
                                       commandId: commandId)
        let allowed: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = self.evaluate(request)
                continuation.resume(returning: ok)
            }
        }
        if allowed {
            commandDidEnd(commandId)
            return nil
        }
        let note = takeNote(commandId: commandId)
        commandDidEnd(commandId)
        let refusal = "Error: \(guestPath) was NOT modified — File Deletion Protection stopped the write."
            + "\n\n" + (note ?? "[minis] CHANGE NOT CONFIRMED. Nothing was written.")
        return refusal
    }

    /// The note a command's deletes produced, or nil. Removes it.
    func takeNote(commandId: String?) -> String? {
        guard let commandId, !commandId.isEmpty else { return nil }
        lock.lock()
        let tally = tallies.removeValue(forKey: commandId)
        // The command is returning while a question of its own is still up:
        // those deletes did not happen either.
        for group in queue where group.outcome == nil && group.total > 0 {
            if group.key.command == commandId {
                if tallies[commandId] == nil { tallies[commandId] = FileGuardTally() }
                for _ in 0..<group.total {
                    tallies[commandId]?.record(folder: group.folderGuestPath, refusal: .interrupted)
                }
            }
        }
        let final = tallies.removeValue(forKey: commandId) ?? tally
        lock.unlock()
        return final?.note()
    }

    /// A command is over: its per-command answers are of no further use.
    func commandDidEnd(_ commandId: String?) {
        guard let commandId, !commandId.isEmpty else { return }
        lock.lock()
        decisions = decisions.filter { $0.key.command != commandId }
        tallies.removeValue(forKey: commandId)
        // Finished verdicts that no guest thread can still be waiting on are
        // dropped. A waiter removes its own entry after it reads it; anything
        // older than a minute is certainly abandoned, so cap growth there.
        if finished.count > 256 { finished.removeAll(keepingCapacity: true) }
        lock.unlock()
    }

    /// A chat was deleted: forget what it was allowed.
    func sessionDidEnd(_ sessionId: String) {
        lock.lock()
        decisions = decisions.filter { $0.key.session != sessionId }
        denials = denials.filter { !$0.key.hasSuffix("|\(sessionId)") }
        windows = windows.filter { !$0.key.hasSuffix("|\(sessionId)") }
        lock.unlock()
    }

    // MARK: Decision

    private func decide(request: FileGuardRequest, root: FileGuardRoot,
                        placement: FileGuardPlacement, key: Key,
                        sessionKey: String) -> FileGuardVerdict {
        let now = uptime()

        // Ask the foreground question BEFORE taking the lock: it may hop to the
        // main thread, and the main thread may already be waiting on `lock`
        // (publishCurrentPrompt), which a synchronous hop under the lock would
        // deadlock. A background/unreachable app cannot answer, so it is refused
        // outright (fail-closed) — never a silent delete.
        let canAsk = canAskProvider()

        var group: Group?
        var isNew = false
        var guestFull = ""
        lock.lock()
        if let decision = decisions[key] {
            decisionTouched(key, now)
            self.lock.unlock()
            switch decision.verdict {
            case .allowOnce, .allowForCommand:
                return .allowOnce
            case .deny(let why):
                recordRefusalLocked(command: key.command, folder: root.guestPath, why: why)
                return .deny(why)
            }
        }
        // Repeat denials: refuse without asking. (Timeouts do not count — nobody
        // was there to be annoyed.)
        if refusesWithoutAskingLocked(folder: root.guestPath, sessionKey: sessionKey, now: now) {
            recordRefusalLocked(command: key.command, folder: root.guestPath, why: .denied)
            lock.unlock()
            fileGuardLog.info("refused without asking (repeated denials) \(root.guestPath)")
            return .deny(.denied)
        }
        let existing = queue.first { $0.key == key && $0.outcome == nil }
        if let existing {
            group = existing
        } else {
            let g = Group(key: key, rootID: root.id,
                          folderName: root.displayName ?? FileGuardPromptName.forRoot(root.id),
                          folderGuestPath: root.guestPath,
                          operation: request.op,
                          canAsk: canAsk,
                          canStopCommand: false,
                          sessionId: request.sessionId,
                          id: UUID().uuidString,
                          lastTick: now)
            queue.append(g)
            group = g
            isNew = true
        }
        guard let group else { lock.unlock(); return .deny(.failed) }
        group.waiting += 1
        group.total += 1
        guestFull = placement.relativePath.isEmpty
            ? root.guestPath : root.guestPath + "/" + placement.relativePath
        if group.samplePaths.count < 5 && !group.samplePaths.contains(guestFull) {
            group.samplePaths.append(guestFull)
        }
        let snapshot = group
        lock.unlock()

        if isNew { publishCurrentPrompt() }

        if !canAsk {
            // Nobody can answer: refuse, never silently delete.
            lock.lock()
            if let live = queue.first(where: { $0.id == snapshot.id && $0.outcome == nil }) {
                finishLocked(live, verdict: .deny(.failed))
            }
            recordRefusalLocked(command: key.command, folder: root.guestPath, why: .failed)
            lock.unlock()
            publishCurrentPrompt()
            fileGuardLog.warning("cannot ask (app not foreground) — refused \(root.guestPath)")
            return .deny(.failed)
        }

        // 4. Wait — no lock held — until answered, timed out, or stopped.
        while true {
            // Its command is over (stopped / timed out): the delete is refused
            // and the question withdrawn.
            if commandOverProvider(request.commandId) {
                lock.lock()
                if let live = queue.first(where: { $0.id == snapshot.id && $0.outcome == nil }) {
                    finishLocked(live, verdict: .deny(.interrupted))
                    recordRefusalLocked(command: key.command, folder: root.guestPath, why: .interrupted)
                }
                lock.unlock()
                publishCurrentPrompt()
                return .deny(.interrupted)
            }
            var timedOut = false
            lock.lock()
            // Answered already: `finishLocked` removed the group from the queue
            // and left the verdict here for exactly this read.
            if let outcome = finished[snapshot.id] {
                // Every waiter joined before the answer; the last reader drops it.
                if let live = queue.first(where: { $0.id == snapshot.id }) {
                    live.waiting -= 1
                } else {
                    finished.removeValue(forKey: snapshot.id)
                }
                lock.unlock()
                return outcome
            }
            if let live = queue.first(where: { $0.id == snapshot.id }) {
                let tick = uptime()
                let delta = min(max(0, tick - live.lastTick), Self.pollSeconds * 2)
                live.lastTick = tick
                live.queuedFor += delta
                if queue.first === live { live.shownFor += delta }
                if live.shownFor >= Self.answerSeconds || live.queuedFor >= Self.queuedSeconds {
                    finishLocked(live, verdict: .deny(.timedOut))
                    recordRefusalLocked(command: key.command, folder: root.guestPath, why: .timedOut)
                    timedOut = true
                }
            } else {
                // No answer and no question: withdrawn or never created.
                lock.unlock()
                return .deny(.interrupted)
            }
            lock.unlock()
            if timedOut {
                publishCurrentPrompt()
                fileGuardLog.info("question timed out \(root.guestPath)")
            }
            Thread.sleep(forTimeInterval: Self.pollSeconds)
        }
    }

    /// The user's answer, delivered by the presenter on the main thread.
    func answer(promptId: String, verdict: FileGuardVerdict) {
        lock.lock()
        guard let group = queue.first(where: { $0.id == promptId && $0.outcome == nil }) else {
            lock.unlock()
            return
        }
        switch verdict {
        case .allowForCommand:
            // Answer every question of the same command and folder at once.
            let same = queue.filter { $0.outcome == nil && $0.key == group.key }
            for g in same { finishLocked(g, verdict: .allowForCommand) }
        case .allowOnce:
            finishLocked(group, verdict: .allowOnce)
        case .deny(let why):
            if why == .denied { recordDenialLocked(group: group) }
            finishLocked(group, verdict: .deny(why))
        }
        lock.unlock()
        publishCurrentPrompt()
    }

    /// The next question to show, or nil.
    var currentPrompt: FileGuardPrompt? {
        lock.lock(); defer { lock.unlock() }
        guard let group = queue.first else { return nil }
        return FileGuardPrompt(id: group.id,
                               folderName: group.folderName,
                               folderGuestPath: group.folderGuestPath,
                               samplePaths: group.samplePaths,
                               waitingCount: group.total,
                               othersWaiting: queue.count - 1,
                               operation: group.operation,
                               sessionId: group.sessionId,
                               canStopCommand: group.canStopCommand,
                               canAsk: group.canAsk)
    }

    /// Push the current question to the presenter (idempotent per epoch).
    func publishCurrentPrompt() {
        lock.lock()
        let prompt = queue.first.map { group in
            FileGuardPrompt(id: group.id,
                            folderName: group.folderName,
                            folderGuestPath: group.folderGuestPath,
                            samplePaths: group.samplePaths,
                            waitingCount: group.total,
                            othersWaiting: queue.count - 1,
                            operation: group.operation,
                            sessionId: group.sessionId,
                            canStopCommand: group.canStopCommand,
                            canAsk: group.canAsk)
        }
        promptEpoch += 1
        let epoch = promptEpoch
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.promptEpoch == epoch
            self.lock.unlock()
            guard stillCurrent else { return }
            if let prompt {
                FileGuardPromptPresenter.shared.present(prompt)
            } else {
                FileGuardPromptPresenter.shared.dismissCurrent()
            }
        }
    }

    // MARK: Internals (lock held)

    private func finishLocked(_ group: Group, verdict: FileGuardVerdict) {
        if group.outcome != nil { return }
        group.outcome = verdict
        finished[group.id] = verdict
        let now = uptime()
        decisions[group.key] = Decision(verdict: verdict, touchedAt: now)
        queue.removeAll { $0 === group }
        queue.first?.lastTick = now
    }

    private func decisionTouched(_ key: Key, _ now: Double) {
        if var d = decisions[key] { d.touchedAt = now; decisions[key] = d }
    }

    private func recordDenialLocked(group: Group) {
        let k = "\(group.folderGuestPath)|\(group.sessionId ?? "")"
        var times = (denials[k] ?? []).filter { uptime() - $0 < Self.denialWindowSeconds }
        times.append(uptime())
        denials[k] = times
    }

    private func refusesWithoutAskingLocked(folder: String, sessionKey: String, now: Double) -> Bool {
        let k = "\(folder)|\(sessionKey)"
        let recent = (denials[k] ?? []).filter { now - $0 < Self.denialWindowSeconds }
        return recent.count >= Self.denialLimit
    }

    private func recordRefusalLocked(command: String, folder: String, why: FileGuardRefusal) {
        if tallies[command] == nil { tallies[command] = FileGuardTally() }
        tallies[command]?.record(folder: folder, refusal: why)
    }

    /// The command a delete is filed under: one question per command and
    /// folder. A delete that cannot be matched to a running command falls into
    /// a short-lived "window" per folder so a burst of deletes from an
    /// unidentifiable process still asks once, not per file.
    private func commandKeyLocked(_ request: FileGuardRequest, _ folder: String, _ session: String) -> String {
        if let id = request.commandId, !id.isEmpty { return id }
        let slot = "\(folder)|\(session)"
        let now = uptime()
        if let index = windows[slot] {
            let key = Key(folder: folder, command: "window:\(index)", session: session)
            if let d = decisions[key], now - d.touchedAt < Self.allowIdleSeconds { return "window:\(index)" }
            decisions.removeValue(forKey: key)
        }
        let index = nextWindow
        nextWindow += 1
        windows[slot] = index
        return "window:\(index)"
    }

    private func pathExists(_ request: FileGuardRequest) -> Bool {
        var st = stat()
        if !request.hostPath.isEmpty {
            return lstat(request.hostPath, &st) == 0
        }
        return true   // cannot tell from a bare guest path; ask anyway
    }

    /// [R19.6] The real host root a recovered item belongs to. Static roots
    /// use their configured host path; a plain-fakefs shadow drops the
    /// guest-relative tail; a hook-routed workspace uses the host layout
    /// `<minisBase>/<sid>/workspace` (its guest-relative path starts with the
    /// sid, so a plain suffix drop would not match the host path).
    private func recordedRootHost(for request: FileGuardRequest, root: FileGuardRoot,
                                  placement: FileGuardPlacement) -> String? {
        let rawHost = FileGuardPaths.canonicalAllowingMissing(request.hostPath)
            ?? FileGuardPaths.tidy(request.hostPath)
        if let explicit = root.hostPath, explicit.isEmpty == false {
            let configured = FileGuardPaths.canonicalAllowingMissing(explicit) ?? FileGuardPaths.tidy(explicit)
            if rawHost == configured || FileGuardPaths.isInside(rawHost, configured) { return explicit }
            return FileGuardPaths.hostRoot(forHostPath: rawHost, relativePath: placement.relativePath) ?? explicit
        }
        if root.id.isWorkspace {
            let basePath = AIChatViewModel.minisPersistentBase.path
            let base = FileGuardPaths.canonicalAllowingMissing(basePath) ?? FileGuardPaths.tidy(basePath)
            if let ws = FileGuardPaths.workspaceHostRoot(forHostPath: rawHost, minisBase: base) { return ws }
            return FileGuardPaths.hostRoot(forHostPath: rawHost, relativePath: placement.relativePath)
        }
        return nil
    }

    /// [R19.6] Host folders reported to the kernel's hard-link alias index:
    /// every protected static root, its plain-fakefs shadow and each known
    /// session's workspace host root while the workspace switch is on.
    private func protectedHostRoots(for config: FileGuardConfiguration) -> [String] {
        var roots: [String] = []
        let rootfsData = FileGuardPaths.tidy(RootfsManager.shared.dataPath.path)
        for root in config.roots where root.isProtected {
            if let host = root.hostPath, host.isEmpty == false { roots.append(host) }
            let guest = FileGuardPaths.tidy(root.guestPath)
            if guest.hasPrefix("/"), rootfsData.hasPrefix("/") {
                roots.append(rootfsData == "/" ? guest : rootfsData + guest)
            }
        }
        if config.workspaceProtected {
            roots.append(contentsOf: MinisFsRouter.shared.workspaceHostRoots())
        }
        var seen = Set<String>()
        return roots.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    // MARK: Test seams

    /// Reset everything to a fresh launch (standalone tests only).
    func resetForTesting() {
        lock.lock()
        queue.removeAll(); decisions.removeAll(); denials.removeAll()
        tallies.removeAll(); windows.removeAll(); nextWindow = 1
        configuration = .empty
        lock.unlock()
    }
}

/// One writable external mount, as the guard needs it.
struct FileGuardMount {
    let id: String
    let name: String
    /// Guest path, e.g. "/var/minis/mounts/Obsidian".
    let guestPath: String
    /// Host path the mount points at.
    let hostPath: String
    let isWritable: Bool

    /// The applied external-mount table, read from the coordinator's
    /// thread-safe snapshot. The guard cannot touch MountedFoldersManager (a
    /// @MainActor singleton) from an iSH worker thread, and this snapshot is
    /// what the guest kernel actually has bound, so it is also the truthful
    /// answer to "which paths can a shell reach".
    static func current() -> [FileGuardMount] {
        ISHExecutionCoordinator.fileGuardMountSnapshot().compactMap { spec in
            // "/var/minis/mounts/<name>" — the last component is the mount name,
            // and the snapshot has no stable id of its own; the guest path is
            // unique per mount (a rename changes it and pushes a new snapshot).
            let guest = spec.linuxDir
            let prefix = AIChatViewModel.minisMountsLinuxDir + "/"
            guard guest.hasPrefix(prefix) else { return nil }
            let name = String(guest.dropFirst(prefix.count))
            guard !name.isEmpty, !name.contains("/") else { return nil }
            return FileGuardMount(id: name, name: name, guestPath: guest,
                                  hostPath: spec.hostPath, isWritable: !spec.readOnly)
        }
    }
}

/// Localised category names used in the dialog when a root has no display name.
enum FileGuardPromptName {
    static func forRoot(_ id: FileGuardRootID) -> String {
        switch id {
        case .shared: return AppLocalized("Shared")
        case .memory: return AppLocalized("Memory & Soul")
        case .skills: return AppLocalized("Skills")
        case .mcpServers: return AppLocalized("MCP Servers")
        case .workspace: return AppLocalized("Workspace")
        case .mount: return AppLocalized("External Folder")
        }
    }

    /// The display name for a guest folder path, using the current table (the
    /// shell pre-check only has the path, not the root id).
    static func forGuestPath(_ guestPath: String, config: FileGuardConfiguration) -> String {
        if let root = config.roots.first(where: { $0.guestPath == guestPath }) {
            return root.displayName ?? forRoot(root.id)
        }
        return AppLocalized("Protected Folder")
    }
}
