import Foundation

/// R18.1 E4: per-job command task state, independent of the view model's
/// historical single `runningCommandPid` slot.
///
/// The shell backend (`ISHExecutionCoordinator`) already supports several
/// in-flight executions per session/workspace and kills them by recorded PID /
/// owner. What it did not have was a stable per-job identity that UI and stop
/// paths could use: `AIChatViewModel.runningCommandPid` held only the most
/// recent PID, so a concurrent sibling's spawn overwrote it and its completion
/// (or a stop) could clear or kill work that belonged to another tool call.
///
/// This registry is the Foundation-only bookkeeping layer for that identity:
///  - A task is keyed by `jobId` (the tool-use id for `shell_execute`) and a
///    monotonically increasing `generation`. A key from an older generation is
///    rejected by `recordSpawn` / `finish`, so a late callback from a previous
///    run can never overwrite the current run's PID or terminal state.
///  - `finish` only transitions a `running` entry; duplicate / late finishes
///    are ignored (no state flip of a sibling, no double terminal write).
///  - `requestStop(jobId:)` marks only that job's current run cancelled and
///    returns only its live PID; a spawn reported after the stop request is
///    answered with `.killImmediately` so the caller can kill that exact PID.
///  - All state is guarded by one `NSLock`; no closure or user code is ever
///    invoked while the lock is held. Nothing here awaits, so it is safe to
///    call from `pidCallback`'s nonisolated context.
///
/// It does NOT kill processes and does not know about iSH: callers translate
/// the returned PID targets into the backend's existing kill primitive
/// (`ISHShellExecutor.killProcessGroup` on `ISHExecutionCoordinator.killQueue`).
enum CommandTaskState: String, Sendable, Equatable {
    case running
    case completed
    case cancelled
    case failed
}

/// Identity of one command run. `generation` distinguishes a later run that
/// reuses the same job id from an earlier one.
struct CommandTaskKey: Hashable, Sendable {
    let jobId: String
    let generation: UInt64
}

struct CommandTaskSnapshot: Equatable, Sendable {
    let jobId: String
    let generation: UInt64
    /// Session that ISSUED the command (VM owner), not the shared workspace
    /// key commands execute under. Lets one VM's snapshot/stop stay scoped to
    /// its own tasks even when parent and child agents share a workspace.
    let sessionId: String?
    let pid: Int32
    let state: CommandTaskState
    let startedAt: Date
    let endedAt: Date?
    let exitCode: Int?
}

struct CommandProcessTarget: Equatable, Sendable {
    let jobId: String
    let pid: Int32
}

/// Result of reporting a process id for a task.
enum CommandSpawnDisposition: Equatable, Sendable {
    /// The task is still running; PID was stored in its snapshot.
    case accepted
    /// The task was already stop-requested before this PID arrived. The PID
    /// was NOT adopted (the entry stays terminal); the caller must kill it.
    case killImmediately
    /// Unknown key or stale generation: ignore completely. In particular do
    /// not kill anything for a stale generation — that PID may belong to a
    /// newer run or another job.
    case ignored
}

final class CommandTaskRegistry: @unchecked Sendable {
    static let shared = CommandTaskRegistry()

    /// Terminal entries kept for snapshots. Active entries are never pruned;
    /// when this many terminal entries exist the oldest terminal one is
    /// dropped on the next `begin`.
    static let defaultRetentionLimit = 128

    private let lock = NSLock()
    private var tasks: [CommandTaskKey: CommandTaskSnapshot] = [:]
    private var generations: [String: UInt64] = [:]
    private var order: [CommandTaskKey] = []
    private let retentionLimit: Int

    init(retentionLimit: Int = CommandTaskRegistry.defaultRetentionLimit) {
        self.retentionLimit = max(1, retentionLimit)
    }

    // MARK: - Lifecycle

    /// Start (or restart) the task for `jobId`. Any still-running entry for
    /// the same `jobId` from the previous generation is closed as `.cancelled`
    /// first; old terminal entries with the same job id are left to retention.
    @discardableResult
    func begin(jobId: String, sessionId: String?, at date: Date = Date()) -> CommandTaskKey {
        lock.lock()
        defer { lock.unlock() }
        let next = (generations[jobId] ?? 0) &+ 1
        generations[jobId] = next
        let key = CommandTaskKey(jobId: jobId, generation: next)
        // Supersede the previous generation if it was still running. Its late
        // callbacks carry the old key and will be rejected by the checks below.
        for (oldKey, var old) in tasks where oldKey.jobId == jobId && old.state == .running {
            old = CommandTaskSnapshot(jobId: old.jobId, generation: old.generation,
                                      sessionId: old.sessionId, pid: old.pid, state: .cancelled,
                                      startedAt: old.startedAt, endedAt: date, exitCode: nil)
            tasks[oldKey] = old
        }
        let snapshot = CommandTaskSnapshot(jobId: jobId, generation: next, sessionId: sessionId,
                                           pid: 0, state: .running, startedAt: date,
                                           endedAt: nil, exitCode: nil)
        tasks[key] = snapshot
        order.append(key)
        pruneLocked()
        return key
    }

    /// Report the OS pid for a spawning task. Returns what the caller should
    /// do with the pid; see `CommandSpawnDisposition`.
    @discardableResult
    func recordSpawn(_ key: CommandTaskKey, pid: Int32) -> CommandSpawnDisposition {
        guard pid > 0 else { return .ignored }
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key] else { return .ignored }
        guard generations[key.jobId] == key.generation else { return .ignored }
        if current.state == .running {
            tasks[key] = CommandTaskSnapshot(jobId: current.jobId, generation: current.generation,
                                             sessionId: current.sessionId, pid: pid,
                                             state: .running, startedAt: current.startedAt,
                                             endedAt: nil, exitCode: nil)
            return .accepted
        }
        // This exact run was stop-requested (or already finished) before the
        // spawn callback landed. A still-running-but-replaced entry never
        // keeps `.running` here: `begin` closes it.
        if current.state == .cancelled && current.pid == 0 {
            return .killImmediately
        }
        return .ignored
    }

    /// Finish a task. Only the current generation and only a `running` entry
    /// are accepted; repeated or late calls return `false` and change nothing.
    @discardableResult
    func finish(_ key: CommandTaskKey, state: CommandTaskState, exitCode: Int? = nil,
                at date: Date = Date()) -> Bool {
        guard state != .running else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key], current.state == .running,
              generations[key.jobId] == key.generation else { return false }
        tasks[key] = CommandTaskSnapshot(jobId: current.jobId, generation: current.generation,
                                         sessionId: current.sessionId, pid: current.pid,
                                         state: state, startedAt: current.startedAt,
                                         endedAt: date, exitCode: exitCode)
        return true
    }

    /// The task's process is gone (the coordinator reported pid 0 on timeout
    /// or stop-abandon) while the task itself is still unwinding. Drop its
    /// PID so it is no longer killable and no longer keeps the legacy
    /// `runningCommandPid` slot busy. Returns true when a live PID was cleared.
    @discardableResult
    func clearPID(_ key: CommandTaskKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key], current.state == .running, current.pid != 0,
              generations[key.jobId] == key.generation else { return false }
        tasks[key] = CommandTaskSnapshot(jobId: current.jobId, generation: current.generation,
                                         sessionId: current.sessionId, pid: 0,
                                         state: .running, startedAt: current.startedAt,
                                         endedAt: nil, exitCode: nil)
        return true
    }

    /// Ask to stop exactly the current run of `jobId`. Marks a running entry
    /// `.cancelled` and returns its live PID (if one was recorded) so the
    /// caller can signal only that process. Other jobs are untouched.
    @discardableResult
    func requestStop(jobId: String, at date: Date = Date()) -> [CommandProcessTarget] {
        lock.lock()
        defer { lock.unlock() }
        guard let generation = generations[jobId] else { return [] }
        let key = CommandTaskKey(jobId: jobId, generation: generation)
        guard let current = tasks[key], current.state == .running else { return [] }
        tasks[key] = CommandTaskSnapshot(jobId: current.jobId, generation: current.generation,
                                         sessionId: current.sessionId, pid: current.pid,
                                         state: .cancelled, startedAt: current.startedAt,
                                         endedAt: date, exitCode: nil)
        return current.pid > 0 ? [CommandProcessTarget(jobId: jobId, pid: current.pid)] : []
    }

    /// Mark every running task of `sessionId` (all sessions when nil) as
    /// cancelled without returning PIDs — used by the batch stop path, which
    /// already kills through `ISHExecutionCoordinator.stopAllNonisolated`.
    /// Returns how many entries changed.
    @discardableResult
    func requestStopAll(sessionId: String?, at date: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var changed = 0
        for (key, current) in tasks where current.state == .running {
            if let sessionId, current.sessionId != sessionId { continue }
            tasks[key] = CommandTaskSnapshot(jobId: current.jobId, generation: current.generation,
                                             sessionId: current.sessionId, pid: current.pid,
                                             state: .cancelled, startedAt: current.startedAt,
                                             endedAt: date, exitCode: nil)
            changed += 1
        }
        return changed
    }

    // MARK: - Queries

    func snapshot(for key: CommandTaskKey) -> CommandTaskSnapshot? {
        lock.lock(); defer { lock.unlock() }
        return tasks[key]
    }

    /// Current-generation snapshot for `jobId`, whatever its state.
    func snapshot(jobId: String) -> CommandTaskSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let generation = generations[jobId] else { return nil }
        return tasks[CommandTaskKey(jobId: jobId, generation: generation)]
    }

    /// Every retained snapshot, oldest `begin` first.
    func snapshots() -> [CommandTaskSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { tasks[$0] }
    }

    /// Running snapshots, oldest first; optionally scoped to one issuing
    /// session.
    func activeSnapshots(sessionId: String? = nil) -> [CommandTaskSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { key -> CommandTaskSnapshot? in
            guard let snapshot = tasks[key], snapshot.state == .running else { return nil }
            if let sessionId, snapshot.sessionId != sessionId { return nil }
            return snapshot
        }
    }

    /// Live PIDs of running tasks, optionally scoped to one issuing session,
    /// oldest task first. Tasks without a reported PID yet are omitted.
    func livePIDs(sessionId: String? = nil) -> [Int32] {
        activeSnapshots(sessionId: sessionId).compactMap { $0.pid > 0 ? $0.pid : nil }
    }

    /// Live PIDs for one job's current generation only.
    func livePIDs(jobId: String) -> [Int32] {
        guard let snapshot = snapshot(jobId: jobId), snapshot.state == .running, snapshot.pid > 0 else { return [] }
        return [snapshot.pid]
    }

    /// Whether `pid` was ever reported by a task of `sessionId` (any state,
    /// while its entry is retained). Used to let the legacy single slot be
    /// cleared only when the PID it holds belonged to the registry — a
    /// concurrent `.device` shell that still writes the legacy slot directly
    /// is not clobbered by an unrelated iSH task finishing.
    func ownsPID(_ pid: Int32, sessionId: String?) -> Bool {
        guard pid > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        return tasks.values.contains { snapshot in
            snapshot.pid == pid && (sessionId == nil || snapshot.sessionId == sessionId)
        }
    }

    /// The most recently started still-running task for `sessionId`, used to
    /// project the registry onto the historical single `runningCommandPid`
    /// slot without letting a finished sibling clear it.
    func latestActive(sessionId: String? = nil) -> CommandTaskSnapshot? {
        activeSnapshots(sessionId: sessionId).last
    }

    /// Test/support hook: drop everything.
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        tasks.removeAll(); generations.removeAll(); order.removeAll()
    }

    // MARK: - Private

    private func pruneLocked() {
        guard order.count > retentionLimit else { return }
        var excess = order.count - retentionLimit
        var index = 0
        while excess > 0, index < order.count {
            let key = order[index]
            if let snapshot = tasks[key], snapshot.state != .running {
                tasks.removeValue(forKey: key)
                order.remove(at: index)
                excess -= 1
            } else {
                index += 1
            }
        }
    }
}

/// Task-local job identity for the shell tool. `executeSingleToolUse` sets it
/// to the tool-use id for the duration of the call; the value is inherited by
/// tasks spawned inside that scope (including `pidCallback`'s MainActor hop).
/// `runRaw` reads it to key `CommandTaskRegistry` without changing any of the
/// legacy `executeCommand` signatures.
enum ShellToolTaskContext {
    @TaskLocal static var jobId: String?
}
