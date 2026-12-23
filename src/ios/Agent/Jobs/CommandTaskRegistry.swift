import Foundation

/// R18.1/R19 E4: per-job command task state, independent of the view model's
/// historical single `runningCommandPid` slot.
///
/// The shell backends (iSH coordinator, device posix_spawn shell and the
/// in-process builtin shell) all run several tasks concurrently and can cancel
/// them by recorded PID / handle / owner. This registry is the Foundation-only
/// bookkeeping layer that gives UI, stop paths and diagnostics a stable
/// per-job identity:
///  - A task is keyed by `jobId` (the tool-use id for `shell_execute`, or a
///    unique `probe:…` id for internal probes) and a monotonically increasing
///    `generation`. A key from an older generation is rejected by `recordSpawn`
///    / `finish`, so a late callback from a previous run can never overwrite
///    the current run's PID or terminal state.
///  - `finish` only transitions a `running` entry; duplicate / late finishes
///    are ignored. `markAbandoned` / `reclaimExpired` close a stopped task that
///    did not exit within the grace period and reclaim timed-out tasks.
///  - `requestStop(jobId:)` marks only that job's current run cancelled, runs
///    its registered cancellation handler (builtin/device handles) outside the
///    lock, and returns only its live PID(s). A spawn reported after the stop
///    request is answered with `.killImmediately`.
///  - All state is guarded by one `NSLock`; no closure or user code is invoked
///    while the lock is held. Nothing here awaits, so it is safe to call from
///    `pidCallback`'s nonisolated context.
///
/// It does NOT kill iSH processes and does not know about iSH/posix_spawn:
/// callers translate the returned targets into the backend's kill primitive.
enum CommandTaskState: String, Sendable, Equatable {
    case running
    case completed
    case cancelled
    case failed
    case abandoned
    case timedOut
}

/// Which backend owns the process. Used by stop paths to choose the matching
/// kill primitive and by diagnostics / the running-tasks panel.
enum CommandTaskSource: String, Sendable, Equatable {
    case ish
    case device
    case builtin
    case probe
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
    let source: CommandTaskSource
    let title: String
    /// Agent job whose run session issued this shell task, when it belongs to a
    /// sub-agent/scheduled run. Linking happens in AgentJobRegistry.markRunning.
    let agentJobId: String?
    /// Set by `requestStop`; a non-nil `abandonDeadline` means the entry is in
    /// its grace window and is still shown as stopping in the running panel.
    let stopRequestedAt: Date?
    let abandonDeadline: Date?
    /// Coordinator deadline (`begin` + timeout). `reclaimExpired` closes an
    /// entry that is still `running` after this instant.
    let timeoutAt: Date?
}

/// Read-only projection shared by the running-tasks panel and diagnostics.
/// Commands and agent jobs are both represented without exposing live objects.
struct RuntimeTaskSnapshot: Equatable, Sendable {
    enum Kind: String, Sendable { case command, agent }
    let id: String
    let kind: Kind
    let title: String
    let state: String
    let sessionId: String?
    let parentSessionId: String?
    let agentJobId: String?
    let pid: Int32
    let startedAt: Date
    let endedAt: Date?
    let source: String
    let isActive: Bool
}

struct CommandProcessTarget: Equatable, Sendable {
    let jobId: String
    let pid: Int32
    let source: CommandTaskSource

    init(jobId: String, pid: Int32, source: CommandTaskSource = .ish) {
        self.jobId = jobId
        self.pid = pid
        self.source = source
    }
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
    /// Default single-tool stop grace before an unexited command is abandoned.
    static let defaultAbandonGrace: TimeInterval = 3

    private let lock = NSLock()
    private var tasks: [CommandTaskKey: CommandTaskSnapshot] = [:]
    private var generations: [String: UInt64] = [:]
    private var order: [CommandTaskKey] = []
    private var cancellations: [CommandTaskKey: @Sendable () -> Void] = [:]
    /// runSessionId -> agent jobId for sub-agent/scheduled runs.
    private var agentJobByRunSession: [String: String] = [:]
    private let retentionLimit: Int

    init(retentionLimit: Int = CommandTaskRegistry.defaultRetentionLimit) {
        self.retentionLimit = max(1, retentionLimit)
    }

    // MARK: - Lifecycle

    /// Start (or restart) the task for `jobId`. Any still-running entry for
    /// the same `jobId` from the previous generation is closed as `.cancelled`
    /// first; old terminal entries with the same job id are left to retention.
    @discardableResult
    func begin(jobId: String, sessionId: String?, source: CommandTaskSource = .ish,
               title: String = "", timeout: TimeInterval? = nil,
               agentJobId: String? = nil, at date: Date = Date()) -> CommandTaskKey {
        lock.lock()
        defer { lock.unlock() }
        let next = (generations[jobId] ?? 0) &+ 1
        generations[jobId] = next
        let key = CommandTaskKey(jobId: jobId, generation: next)
        // Supersede the previous generation if it was still running. Its late
        // callbacks carry the old key and will be rejected by the checks below.
        for oldKey in Array(tasks.keys) where oldKey.jobId == jobId {
            guard let old = tasks[oldKey], old.state == .running else { continue }
            tasks[oldKey] = old.closedSnapshot(state: .cancelled, at: date, exitCode: nil, pid: old.pid,
                                               stopRequestedAt: date, abandonDeadline: nil)
        }
        let resolvedAgentJob: String? = {
            if let agentJobId { return agentJobId }
            guard let sessionId else { return nil }
            return agentJobByRunSession[sessionId]
        }()
        let timeoutAt = timeout.flatMap { $0 > 0 ? date.addingTimeInterval($0) : nil }
        let snapshot = CommandTaskSnapshot(jobId: jobId, generation: next, sessionId: sessionId,
                                           pid: 0, state: .running, startedAt: date,
                                           endedAt: nil, exitCode: nil, source: source,
                                           title: title, agentJobId: resolvedAgentJob,
                                           stopRequestedAt: nil, abandonDeadline: nil,
                                           timeoutAt: timeoutAt)
        tasks[key] = snapshot
        cancellations.removeValue(forKey: oldKeyForSameJobLocked(jobId: jobId, generation: next - 1))
        order.append(key)
        pruneLocked()
        return key
    }

    /// Register a backend cancellation handler (device/builtin shell handles)
    /// invoked by `requestStop` outside the lock. iSH tasks are signalled by
    /// their PID targets on `ISHExecutionCoordinator.killQueue` instead.
    func attachCancellation(_ key: CommandTaskKey, _ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard tasks[key] != nil, generations[key.jobId] == key.generation else { return }
        cancellations[key] = handler
    }

    /// Report the OS pid for a spawning task. Returns what the caller should
    /// do with the pid; see `CommandSpawnDisposition`.
    @discardableResult
    func recordSpawn(_ key: CommandTaskKey, pid: Int32) -> CommandSpawnDisposition {
        guard pid > 0 else { return .ignored }
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key], current.state == .running else {
            if let current = tasks[key], generations[key.jobId] == key.generation,
               current.pid == 0, current.stopRequestedAt != nil {
                return .killImmediately
            }
            return .ignored
        }
        guard generations[key.jobId] == key.generation else { return .ignored }
        tasks[key] = current.with(pid: pid)
        return .accepted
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
        tasks[key] = current.closedSnapshot(state: state, at: date, exitCode: exitCode,
                                            pid: current.pid, stopRequestedAt: current.stopRequestedAt,
                                            abandonDeadline: nil)
        cancellations.removeValue(forKey: key)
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
        tasks[key] = current.with(pid: 0)
        return true
    }

    /// Ask to stop exactly the current run of `jobId`. Marks a running entry
    /// `.cancelled` (with a grace deadline) and returns its live PID so the
    /// caller can signal only that process. Other jobs are untouched. A
    /// registered cancellation handler runs outside the lock.
    @discardableResult
    func requestStop(jobId: String, at date: Date = Date(),
                     grace: TimeInterval = CommandTaskRegistry.defaultAbandonGrace) -> [CommandProcessTarget] {
        lock.lock()
        guard let generation = generations[jobId] else { lock.unlock(); return [] }
        let key = CommandTaskKey(jobId: jobId, generation: generation)
        guard let current = tasks[key], current.state == .running else { lock.unlock(); return [] }
        let deadline = date.addingTimeInterval(max(0, grace))
        let stopped = current.closedSnapshot(state: .cancelled, at: date, exitCode: nil,
                                             pid: current.pid, stopRequestedAt: date,
                                             abandonDeadline: deadline)
        tasks[key] = stopped
        let handler = cancellations[key]
        let targets = current.pid > 0
            ? [CommandProcessTarget(jobId: jobId, pid: current.pid, source: current.source)] : []
        lock.unlock()
        handler?()
        return targets
    }

    /// Mark every running task of `sessionId` (all sessions when nil) as
    /// cancelled, run their cancellation handlers, and return how many entries
    /// changed. The batch stop path also kills iSH/device PIDs through the
    /// coordinator's owner-scoped sweep.
    @discardableResult
    func requestStopAll(sessionId: String?, at date: Date = Date(),
                        grace: TimeInterval = CommandTaskRegistry.defaultAbandonGrace) -> Int {
        var handlers: [@Sendable () -> Void] = []
        lock.lock()
        var changed = 0
        let deadline = date.addingTimeInterval(max(0, grace))
        for key in Array(tasks.keys) {
            guard let current = tasks[key], current.state == .running else { continue }
            if let sessionId, current.sessionId != sessionId { continue }
            tasks[key] = current.closedSnapshot(state: .cancelled, at: date, exitCode: nil,
                                                pid: current.pid, stopRequestedAt: date,
                                                abandonDeadline: deadline)
            if let handler = cancellations[key] { handlers.append(handler) }
            changed += 1
        }
        lock.unlock()
        for handler in handlers { handler() }
        return changed
    }

    /// Record that the backend abandoned a command after the stop grace: it is
    /// no longer awaited and its process is left behind. Accepts the running
    /// entry or an already stop-requested (`.cancelled`) one.
    @discardableResult
    func markAbandoned(_ key: CommandTaskKey, at date: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key], generations[key.jobId] == key.generation,
              current.state == .running || current.state == .cancelled else { return false }
        tasks[key] = current.closedSnapshot(state: .abandoned, at: date, exitCode: nil,
                                            pid: 0, stopRequestedAt: current.stopRequestedAt ?? date,
                                            abandonDeadline: nil)
        cancellations.removeValue(forKey: key)
        return true
    }

    /// Record a coordinator timeout (explicit path; `reclaimExpired` performs
    /// the same transition lazily from `timeoutAt`).
    @discardableResult
    func markTimedOut(_ key: CommandTaskKey, at date: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = tasks[key], generations[key.jobId] == key.generation,
              current.state == .running || current.state == .cancelled else { return false }
        tasks[key] = current.closedSnapshot(state: .timedOut, at: date, exitCode: nil,
                                            pid: 0, stopRequestedAt: current.stopRequestedAt,
                                            abandonDeadline: nil)
        cancellations.removeValue(forKey: key)
        return true
    }

    /// Reclaim tasks whose timeout elapsed while still `running`, and stopped
    /// tasks whose abandon grace elapsed while still `.cancelled`. Returns the
    /// number of entries transitioned. Callers tick this from the UI/diagnostic
    /// snapshot path; `snapshots()` itself stays a pure read.
    @discardableResult
    func reclaimExpired(at date: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var changed = 0
        for key in Array(tasks.keys) {
            guard let current = tasks[key] else { continue }
            guard generations[key.jobId] == key.generation else { continue }
            if current.state == .running, let deadline = current.timeoutAt, date >= deadline {
                tasks[key] = current.closedSnapshot(state: .timedOut, at: deadline, exitCode: nil,
                                                    pid: 0, stopRequestedAt: current.stopRequestedAt,
                                                    abandonDeadline: nil)
                cancellations.removeValue(forKey: key)
                changed += 1
            } else if current.state == .cancelled, let deadline = current.abandonDeadline, date >= deadline {
                tasks[key] = current.closedSnapshot(state: .abandoned, at: deadline, exitCode: nil,
                                                    pid: 0, stopRequestedAt: current.stopRequestedAt,
                                                    abandonDeadline: nil)
                cancellations.removeValue(forKey: key)
                changed += 1
            }
        }
        return changed
    }

    // MARK: - Agent job mapping

    /// Link a running agent job to the session its shell tasks are issued by.
    /// Child VMs file their commands under `job.runSessionId`, so `begin` stamps
    /// them with this agent job id for the unified running-tasks snapshot.
    func linkAgentJob(jobId: String, runSessionId: String) {
        lock.lock()
        agentJobByRunSession[runSessionId] = jobId
        lock.unlock()
    }

    func unlinkAgentJob(jobId: String) {
        lock.lock()
        agentJobByRunSession = agentJobByRunSession.filter { $0.value != jobId }
        lock.unlock()
    }

    func agentJobId(forSession sessionId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return agentJobByRunSession[sessionId]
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

    /// Every retained snapshot, oldest `begin` first. Pure read (no lazy
    /// reclaim); call `reclaimExpired(at:)` first when terminal freshness
    /// matters.
    func snapshots() -> [CommandTaskSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { tasks[$0] }
    }

    /// Read-only projection for the running-tasks panel. Includes running
    /// entries and stop-in-grace (`cancelled` with a future abandon deadline).
    func runtimeSnapshots(sessionId: String? = nil, includeTerminal: Bool = false,
                          at now: Date = Date()) -> [RuntimeTaskSnapshot] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { key -> RuntimeTaskSnapshot? in
            guard let snapshot = tasks[key] else { return nil }
            if let sessionId, snapshot.sessionId != sessionId { return nil }
            let inGrace = snapshot.state == .cancelled && (snapshot.abandonDeadline ?? .distantPast) > now
            let active = snapshot.state == .running || inGrace
            if !includeTerminal && !active { return nil }
            return RuntimeTaskSnapshot(id: snapshot.jobId, kind: .command, title: snapshot.title,
                                       state: snapshot.state.rawValue, sessionId: snapshot.sessionId,
                                       parentSessionId: nil, agentJobId: snapshot.agentJobId,
                                       pid: snapshot.pid, startedAt: snapshot.startedAt,
                                       endedAt: snapshot.endedAt, source: snapshot.source.rawValue,
                                       isActive: active)
        }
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
        cancellations.removeAll(); agentJobByRunSession.removeAll()
    }

    // MARK: - Private

    private func oldKeyForSameJobLocked(jobId: String, generation: UInt64) -> CommandTaskKey {
        CommandTaskKey(jobId: jobId, generation: generation)
    }

    private func pruneLocked() {
        guard order.count > retentionLimit else { return }
        var excess = order.count - retentionLimit
        var index = 0
        while excess > 0, index < order.count {
            let key = order[index]
            if let snapshot = tasks[key], snapshot.state != .running {
                tasks.removeValue(forKey: key)
                cancellations.removeValue(forKey: key)
                order.remove(at: index)
                excess -= 1
            } else {
                index += 1
            }
        }
    }
}

private extension CommandTaskSnapshot {
    func with(pid newPID: Int32) -> CommandTaskSnapshot {
        CommandTaskSnapshot(jobId: jobId, generation: generation, sessionId: sessionId,
                            pid: newPID, state: state, startedAt: startedAt, endedAt: endedAt,
                            exitCode: exitCode, source: source, title: title,
                            agentJobId: agentJobId, stopRequestedAt: stopRequestedAt,
                            abandonDeadline: abandonDeadline, timeoutAt: timeoutAt)
    }

    func closedSnapshot(state newState: CommandTaskState, at date: Date, exitCode newExitCode: Int?,
                        pid newPID: Int32, stopRequestedAt newStopRequestedAt: Date?,
                        abandonDeadline newAbandonDeadline: Date?) -> CommandTaskSnapshot {
        CommandTaskSnapshot(jobId: jobId, generation: generation, sessionId: sessionId,
                            pid: newPID, state: newState, startedAt: startedAt, endedAt: date,
                            exitCode: newExitCode, source: source, title: title,
                            agentJobId: agentJobId, stopRequestedAt: newStopRequestedAt,
                            abandonDeadline: newAbandonDeadline, timeoutAt: timeoutAt)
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
