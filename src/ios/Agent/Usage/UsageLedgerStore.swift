//
//  UsageLedgerStore.swift
//  Minis - persisted usage ledger for sub-agent / run sessions (Agent/Usage)
//
//  R19.2 N2. `AIChatViewModel.sessionTokenStats` used to add child usage only
//  while the child's view model was still resident in `ViewModelCache`. Once
//  the cache evicted a finished child (or the app relaunched) the parent's
//  "this conversation" totals silently lost that child's tokens even though
//  the messages were still in SQLite.
//
//  This store is an independent, bounded JSON ledger in Application Support.
//  It is deliberately NOT a second global usage database: `UsageStatsView`
//  already reads every message row (including child-session rows) through
//  `ChatStore.fetchUsageStats()`, so the ledger is only consulted by a
//  parent's single-session summary. Keying by `runSessionId` makes every
//  terminal write idempotent: repeated finishes update one row instead of
//  adding tokens twice.
//
//  Capture is zero-intrusion: the store observes the existing
//  `.agentJobDidFinish` notification (posted by AgentJobRegistry.finish for
//  done/cancelled/failed/timeout) and `.sessionDidUpdate` (a running child's
//  persisted messages) and reads the live child view model while it is still
//  in `ViewModelCache`. No writes to AgentJobRegistry, HelperRunner or
//  Persistence are required. Call `UsageLedgerStore.shared.installObservers()`
//  once at launch (and before the first child can finish).
//

import Foundation
import os.log

private let usageLedgerLogger = AppLogger(category: "UsageLedger")

/// Four additive token buckets, with the same meaning as `sessionTokenStats`.
struct UsageLedgerTotals: Equatable, Sendable {
    var input: Int = 0
    var output: Int = 0
    var cacheRead: Int = 0
    var cacheWrite: Int = 0

    static let zero = UsageLedgerTotals()

    var isEmpty: Bool { input == 0 && output == 0 && cacheRead == 0 && cacheWrite == 0 }

    mutating func add(_ other: UsageLedgerTotals) {
        input += max(0, other.input)
        output += max(0, other.output)
        cacheRead += max(0, other.cacheRead)
        cacheWrite += max(0, other.cacheWrite)
    }
}

/// One persisted row per run session. `parentSessionId` is nil for a job whose
/// target is not a hidden child (scheduled `.new` / `.followUp` / `.rerun`);
/// such rows are diagnostics only and never folded into a parent summary.
struct UsageLedgerEntry: Codable, Equatable, Sendable {
    var parentSessionId: String?
    var runSessionId: String
    var jobId: String
    var model: String?
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    /// Last time this row was refreshed (a running snapshot or terminal write).
    var updatedAt: Date
    /// Set only on a terminal write.
    var finishedAt: Date?
    /// `AgentJobState.rawValue` ("pending" / "running" / "done" / "cancelled" /
    /// "failed" / "timeout"). "completed" is accepted as an alias for "done".
    var status: String

    init(parentSessionId: String? = nil,
         runSessionId: String,
         jobId: String,
         model: String? = nil,
         inputTokens: Int = 0,
         outputTokens: Int = 0,
         cacheReadTokens: Int = 0,
         cacheWriteTokens: Int = 0,
         updatedAt: Date = Date(),
         finishedAt: Date? = nil,
         status: String) {
        self.parentSessionId = parentSessionId
        self.runSessionId = runSessionId
        self.jobId = jobId
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.status = status
    }

    var isTerminal: Bool {
        switch status {
        case "done", "completed", "cancelled", "failed", "timeout": return true
        default: return false
        }
    }

    var totals: UsageLedgerTotals {
        UsageLedgerTotals(input: max(0, inputTokens), output: max(0, outputTokens),
                          cacheRead: max(0, cacheReadTokens), cacheWrite: max(0, cacheWriteTokens))
    }
}

// BEGIN UsageLedgerPolicy
/// Pure, Foundation-only merge/sum rules behind `UsageLedgerStore`. Kept in
/// one marker-delimited block so the standalone harness can compile and
/// execute the shipping code without UIKit or the rest of the app.
enum UsageLedgerPolicy {
    /// A row is roughly 200 bytes of JSON; 2000 rows stay well under 1 MB.
    static let defaultCapacity = 2000

    /// Merge `incoming` into `entries` by `runSessionId`.
    ///
    ///  - Repeated terminal writes for one run replace the same row: summing
    ///    the ledger can never double-count.
    ///  - A late non-terminal snapshot never downgrades a terminal row.
    ///  - Per-bucket values only move up, so an out-of-order or partially
    ///    reloaded view model cannot erase tokens already observed for the run.
    static func upsert(_ incoming: UsageLedgerEntry, into entries: inout [UsageLedgerEntry],
                       capacity: Int = defaultCapacity) {
        var incoming = incoming
        incoming.inputTokens = max(0, incoming.inputTokens)
        incoming.outputTokens = max(0, incoming.outputTokens)
        incoming.cacheReadTokens = max(0, incoming.cacheReadTokens)
        incoming.cacheWriteTokens = max(0, incoming.cacheWriteTokens)

        if let index = entries.firstIndex(where: { $0.runSessionId == incoming.runSessionId }) {
            let old = entries[index]
            var merged = incoming
            merged.inputTokens = max(old.inputTokens, incoming.inputTokens)
            merged.outputTokens = max(old.outputTokens, incoming.outputTokens)
            merged.cacheReadTokens = max(old.cacheReadTokens, incoming.cacheReadTokens)
            merged.cacheWriteTokens = max(old.cacheWriteTokens, incoming.cacheWriteTokens)
            if old.isTerminal {
                // The first terminal write owns both the outcome and its end
                // time; later snapshots/rewrites only refresh counters.
                merged.finishedAt = old.finishedAt ?? merged.finishedAt
            } else if merged.finishedAt == nil {
                merged.finishedAt = old.finishedAt
            }
            if merged.updatedAt < old.updatedAt { merged.updatedAt = old.updatedAt }
            if merged.jobId.isEmpty { merged.jobId = old.jobId }
            if merged.parentSessionId == nil { merged.parentSessionId = old.parentSessionId }
            if merged.model == nil { merged.model = old.model }
            // A terminal row never downgrades to a late running snapshot, and
            // a later terminal rewrite keeps the first reported outcome while
            // still allowing its token buckets to rise. A late snapshot may
            // therefore refresh numbers/updatedAt, never status/finishedAt.
            if old.isTerminal { merged.status = old.status }
            entries[index] = merged
        } else {
            entries.append(incoming)
        }
        trim(&entries, capacity: capacity)
    }

    /// Sum terminal and running rows for one parent, leaving out run sessions
    /// the caller is already counting from the live cache. `excluding` is the
    /// anti-double-count guard between the resident child path and this ledger.
    static func totals(forParent parentSessionId: String, in entries: [UsageLedgerEntry],
                       excludingRunSessionIds: Set<String> = []) -> UsageLedgerTotals {
        var totals = UsageLedgerTotals()
        for entry in entries where entry.parentSessionId == parentSessionId {
            if excludingRunSessionIds.contains(entry.runSessionId) { continue }
            totals.add(entry.totals)
        }
        return totals
    }

    /// Bound the ledger: oldest terminal rows are dropped first, then oldest
    /// non-terminal snapshots (a run killed before its terminal write) only if
    /// the bound is still exceeded. Ties break on runSessionId for determinism.
    static func trim(_ entries: inout [UsageLedgerEntry], capacity: Int) {
        let cap = max(1, capacity)
        guard entries.count > cap else { return }
        entries.sort { lhs, rhs in
            if lhs.isTerminal != rhs.isTerminal { return lhs.isTerminal }
            let lt = lhs.finishedAt ?? lhs.updatedAt
            let rt = rhs.finishedAt ?? rhs.updatedAt
            if lt != rt { return lt < rt }
            return lhs.runSessionId < rhs.runSessionId
        }
        entries.removeFirst(entries.count - cap)
    }
}
// END UsageLedgerPolicy

/// Main-actor store. Reads are synchronous so `sessionTokenStats` can stay a
/// computed property; writes from the runtime are cheap (one in-memory merge
/// plus a debounced atomic JSON save, flushed immediately on a terminal row).
@MainActor
final class UsageLedgerStore {
    static let shared = UsageLedgerStore(fileURL: UsageLedgerStore.defaultURL)
    static let capacity = UsageLedgerPolicy.defaultCapacity

    /// Independent file, not `minis.db` and not UserDefaults: survives a
    /// relaunch and cannot be disturbed by ChatStore migrations.
    nonisolated static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MinisChat", isDirectory: true)
            .appendingPathComponent("usage-ledger.json")
    }

    private let fileURL: URL?
    private var records: [UsageLedgerEntry] = []
    private var observers: [NSObjectProtocol] = []
    private var observersInstalled = false
    private var pendingSave: Task<Void, Never>?

    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([UsageLedgerEntry].self, from: data) {
            records = decoded
            UsageLedgerPolicy.trim(&records, capacity: Self.capacity)
        }
    }

    /// Idempotent. Installs the two runtime observers once.
    func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default

        // Posted synchronously by AgentJobRegistry.finish for every terminal
        // state. The child view model is still in ViewModelCache at this point
        // (running children are never LRU-evicted), so this is the last safe
        // chance to snapshot its final usage before eviction.
        observers.append(center.addObserver(forName: .agentJobDidFinish, object: nil, queue: .main) { [weak self] note in
            guard let jobId = note.object as? String else { return }
            Task { @MainActor [weak self] in self?.captureFinished(jobId: jobId) }
        })

        // ChatStore posts this after a message row lands. For a running child
        // session, snapshot its usage mid-run so a crash/kill before finish
        // still leaves the last observed totals on disk.
        observers.append(center.addObserver(forName: .sessionDidUpdate, object: nil, queue: .main) { [weak self] note in
            guard let sessionId = note.object as? String else { return }
            Task { @MainActor [weak self] in self?.captureRunning(sessionId: sessionId) }
        })
    }

    // MARK: - Reads

    /// Usage for a parent session across persisted child runs, optionally
    /// excluding run sessions the caller already counted from the live cache.
    func totals(forParent parentSessionId: String,
                excludingRunSessionIds: Set<String> = []) -> UsageLedgerTotals {
        UsageLedgerPolicy.totals(forParent: parentSessionId, in: records,
                                 excludingRunSessionIds: excludingRunSessionIds)
    }

    func entry(forRunSessionId runSessionId: String) -> UsageLedgerEntry? {
        records.first(where: { $0.runSessionId == runSessionId })
    }

    /// Read-only snapshot (diagnostics and tests).
    func snapshot() -> [UsageLedgerEntry] { records }

    /// Insert or refresh one row. Public so a future explicit producer can
    /// write without duplicating the merge rules.
    func upsert(_ entry: UsageLedgerEntry) {
        UsageLedgerPolicy.upsert(entry, into: &records, capacity: Self.capacity)
        if entry.isTerminal {
            flush()
        } else {
            scheduleFlush()
        }
    }

    /// Write the ledger now. Also safe to call when the app moves to the
    /// background, so a debounced running snapshot is not lost to suspension.
    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let fileURL, let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            usageLedgerLogger.error("[UsageLedger] save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Capture (private)

    /// A child's message was persisted. Only jobs whose run session is this
    /// session and still pending/running are snapshotted; finished sessions are
    /// owned by the terminal path.
    private func captureRunning(sessionId: String) {
        guard let job = AgentJobRegistry.shared.jobs.values.first(where: { $0.runSessionId == sessionId }),
              job.state == .running || job.state == .pending else { return }
        guard let child = ViewModelCache.shared.get(for: sessionId) else { return }
        record(job: job, child: child, status: job.state.rawValue, finishedAt: nil)
    }

    /// The registry closed a job. `job.state` is already terminal and
    /// `job.finishedAt` is stamped; the child VM (if still resident) holds the
    /// complete cumulative counters for the run.
    private func captureFinished(jobId: String) {
        guard let job = AgentJobRegistry.shared.job(id: jobId), let runId = job.runSessionId else { return }
        let child = ViewModelCache.shared.get(for: runId)
        record(job: job, child: child, status: job.state.rawValue,
               finishedAt: job.finishedAt ?? Date())
    }

    private func record(job: AgentJob, child: AIChatViewModel?, status: String, finishedAt: Date?) {
        guard let runId = job.runSessionId, !runId.isEmpty else { return }
        let identity = job.modelIdentity
        let model = identity?.effectiveModel ?? identity?.resolvedModelId
        let now = Date()

        guard let child else {
            // The VM was already evicted: close the last running snapshot we
            // wrote, keeping its usage. With neither a VM nor a snapshot there
            // is nothing trustworthy to persist.
            guard var existing = records.first(where: { $0.runSessionId == runId }) else { return }
            existing.jobId = job.id
            existing.parentSessionId = job.target.parentSessionId ?? existing.parentSessionId
            existing.model = model ?? existing.model
            existing.status = status
            existing.finishedAt = finishedAt ?? now
            existing.updatedAt = now
            upsert(existing)
            return
        }

        // `child.sessionTokenStats` is the aggregate for that run: the child's
        // own counters plus any persisted grandchild rows. Storing the aggregate
        // keeps nested sub-agents visible in the top-level parent without the
        // parent also summing the grandchild rows (their parent is the child).
        let stats = child.sessionTokenStats
        let entry = UsageLedgerEntry(parentSessionId: job.target.parentSessionId,
                                     runSessionId: runId,
                                     jobId: job.id,
                                     model: model,
                                     inputTokens: stats.input,
                                     outputTokens: stats.output,
                                     cacheReadTokens: stats.cacheRead,
                                     cacheWriteTokens: stats.cacheWrite,
                                     updatedAt: now,
                                     finishedAt: finishedAt,
                                     status: status)
        upsert(entry)

        if entry.isTerminal {
            usageLedgerLogger.info("[UsageLedger] \(status) run=\(runId.prefix(8)) in=\(entry.inputTokens) out=\(entry.outputTokens) cacheRead=\(entry.cacheReadTokens) cacheWrite=\(entry.cacheWriteTokens) rows=\(records.count)")
        }
    }

    private func scheduleFlush() {
        guard pendingSave == nil else { return }
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled else { return }
            self.pendingSave = nil
            self.flush()
        }
    }
}
