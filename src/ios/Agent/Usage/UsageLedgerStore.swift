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
//  done/cancelled/failed/timeout), `.sessionDidUpdate` (a running child's
//  persisted messages), `.sessionAgentLoopDidEnd`, and the activity tracker's
//  published sets so a run gets a placeholder row as soon as it starts, even
//  if it never produces a `.sessionDidUpdate` snapshot. It reads the live child
//  view model while it is still in `ViewModelCache`. No writes to
//  AgentJobRegistry, HelperRunner or Persistence are required. Call
//  `UsageLedgerStore.shared.installObservers()` once at launch (and before the
//  first child can finish).
//

import Combine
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
    /// Every distinct model id observed for this run, in first-seen order.
    /// `model` stays the latest primary id for older readers; `modelIds` keeps
    /// the full history when a single run falls back to another model.
    var modelIds: [String] = []
    /// False only for a placeholder written before any live child view model
    /// was available to read `sessionTokenStats` from. Legacy rows (and rows
    /// written while the live VM was present) decode as true. A placeholder's
    /// zero buckets mean "not sampled yet", never "measured zero tokens".
    var hasUsageSample: Bool = true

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
         status: String,
         modelIds: [String] = [],
         hasUsageSample: Bool = true) {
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
        self.modelIds = modelIds
        self.hasUsageSample = hasUsageSample
    }

    private enum CodingKeys: String, CodingKey {
        case parentSessionId, runSessionId, jobId, model
        case inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens
        case updatedAt, finishedAt, status, modelIds, hasUsageSample
    }

    /// Explicit decoder so ledgers written before R19.4 (no `modelIds` /
    /// `hasUsageSample` keys) still load and keep counting.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        parentSessionId = try c.decodeIfPresent(String.self, forKey: .parentSessionId)
        runSessionId = try c.decode(String.self, forKey: .runSessionId)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model)
        inputTokens = try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        outputTokens = try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        cacheWriteTokens = try c.decodeIfPresent(Int.self, forKey: .cacheWriteTokens) ?? 0
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "running"
        modelIds = try c.decodeIfPresent([String].self, forKey: .modelIds) ?? []
        hasUsageSample = try c.decodeIfPresent(Bool.self, forKey: .hasUsageSample) ?? true
    }

    /// Every model id observed for the run, de-duplicated in first-seen order.
    /// Legacy rows that only have `model` derive their single id from it.
    var allModelIds: [String] {
        let history = modelIds.isEmpty ? (model.map { [$0] } ?? []) : modelIds
        return UsageLedgerPolicy.normalizedModelIds(history + (model.map { [$0] } ?? []))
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

    /// Trim empty ids and keep first-seen order without duplicates.
    static func normalizedModelIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in ids {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    /// Merge `incoming` into `entries` by `runSessionId`.
    ///
    ///  - Repeated terminal writes for one run replace the same row: summing
    ///    the ledger can never double-count.
    ///  - A late non-terminal snapshot never downgrades a terminal row.
    ///  - Per-bucket values only move up, so an out-of-order or partially
    ///    reloaded view model cannot erase tokens already observed for the run.
    ///  - Model ids are unioned across the run's snapshots; a cross-model run
    ///    keeps every id it was observed on.
    ///  - A placeholder written before any live sample (`hasUsageSample ==
    ///    false`) never clears a later real sample's flag or counters.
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
            merged.modelIds = normalizedModelIds(old.allModelIds + incoming.allModelIds)
            if let primary = merged.model, !merged.modelIds.contains(primary) {
                merged.modelIds.append(primary)
            }
            // A placeholder never erases an observed sample; only a real
            // sample turns the flag on.
            merged.hasUsageSample = old.hasUsageSample || incoming.hasUsageSample
            // A terminal row never downgrades to a late running snapshot, and
            // a later terminal rewrite keeps the first reported outcome while
            // still allowing its token buckets to rise. A late snapshot may
            // therefore refresh numbers/updatedAt, never status/finishedAt.
            if old.isTerminal { merged.status = old.status }
            entries[index] = merged
        } else {
            incoming.modelIds = normalizedModelIds(incoming.allModelIds)
            entries.append(incoming)
        }
        trim(&entries, capacity: capacity)
    }

    /// Drop a deleted session and every run nested under it. Rows whose
    /// `parentSessionId` or `runSessionId` is the session itself go first; any
    /// row parented to one of those dropped run ids (grandchildren and deeper)
    /// follows to a fixed point, so a parent deletion never leaves orphan
    /// descendant usage summable under a dead id.
    static func removeSession(_ sessionId: String, from entries: inout [UsageLedgerEntry]) {
        guard !sessionId.isEmpty else { return }
        var deleted: Set<String> = [sessionId]
        var grew = true
        while grew {
            grew = false
            for entry in entries where !deleted.contains(entry.runSessionId) {
                if let parent = entry.parentSessionId, deleted.contains(parent) {
                    deleted.insert(entry.runSessionId)
                    grew = true
                }
            }
        }
        entries.removeAll { deleted.contains($0.runSessionId) || ($0.parentSessionId.map { deleted.contains($0) } ?? false) }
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
    private var cancellables: [AnyCancellable] = []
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

    /// Idempotent. Installs the runtime observers once.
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

        // R19.4: the loop-end signal is a safe pre-terminal snapshot point even
        // for a run that persisted no message row while running.
        observers.append(center.addObserver(forName: .sessionAgentLoopDidEnd, object: nil, queue: .main) { [weak self] note in
            guard let sessionId = note.object as? String else { return }
            Task { @MainActor [weak self] in self?.captureRunning(sessionId: sessionId) }
        })

        // R19.4: run-start / missing-snapshot hook without touching the job
        // registry. `markRunning` pushes the parent into
        // `delegatingSessions`, and the child's loop pushes its id into
        // `activeSessions`; either publication lets us seed a placeholder row
        // immediately from `AgentJobRegistry.shared.jobs`. Subscribing also
        // delivers the current value, so a late install catches live runs.
        let tracker = SessionActivityTracker.shared
        cancellables.append(tracker.$activeSessions.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.captureLiveJobs() }
        })
        cancellables.append(tracker.$delegatingSessions.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.captureLiveJobs() }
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

    /// Drop every ledger row owned by a deleted session: rows for child runs
    /// parented to it and any row whose run session is the id itself (plus
    /// nested descendants). Persists immediately so a deleted conversation's
    /// usage cannot come back after relaunch. Callers live in ChatStore's
    /// session-deletion funnel, which is outside this store's file scope.
    func removeSession(sessionId: String) {
        let before = records.count
        UsageLedgerPolicy.removeSession(sessionId, from: &records)
        guard records.count != before else { return }
        flush()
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

    /// A child's message was persisted, or its loop ended. Only jobs whose run
    /// session is this session and still pending/running are snapshotted;
    /// finished sessions are owned by the terminal path. If the child VM is
    /// already gone this still refreshes/creates a placeholder (unknown usage
    /// stays flagged `hasUsageSample == false`).
    private func captureRunning(sessionId: String) {
        guard let job = AgentJobRegistry.shared.jobs.values.first(where: { $0.runSessionId == sessionId }),
              job.state == .running || job.state == .pending else { return }
        let child = ViewModelCache.shared.get(for: sessionId)
        record(job: job, child: child, status: job.state.rawValue, finishedAt: nil)
    }

    /// Seed/refresh a row for every live run. Called when the activity tracker
    /// publishes a start signal. Existing sampled or terminal rows are left
    /// alone; a placeholder is upgraded once its child VM becomes resident.
    private func captureLiveJobs() {
        for job in AgentJobRegistry.shared.jobs.values
        where job.state == .running || job.state == .pending {
            guard let runId = job.runSessionId, !runId.isEmpty else { continue }
            let child = ViewModelCache.shared.get(for: runId)
            if let existing = records.first(where: { $0.runSessionId == runId }) {
                if existing.isTerminal || existing.hasUsageSample || child == nil { continue }
            }
            record(job: job, child: child, status: job.state.rawValue, finishedAt: nil)
        }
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

        // `child.sessionTokenStats` is the aggregate for that run: the child's
        // own counters plus any persisted grandchild rows. Storing the aggregate
        // keeps nested sub-agents visible in the top-level parent without the
        // parent also summing the grandchild rows (their parent is the child).
        // Without a resident VM the run's usage is unknown: write a placeholder
        // (or close the last snapshot) with zero/current buckets and
        // `hasUsageSample == false` only when no earlier real sample exists, so
        // a missing view model is never reported as a measured zero.
        var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
        var hasSample = false
        if let child {
            let stats = child.sessionTokenStats
            input = stats.input
            output = stats.output
            cacheRead = stats.cacheRead
            cacheWrite = stats.cacheWrite
            hasSample = true
        }
        let entry = UsageLedgerEntry(parentSessionId: job.target.parentSessionId,
                                     runSessionId: runId,
                                     jobId: job.id,
                                     model: model,
                                     inputTokens: input,
                                     outputTokens: output,
                                     cacheReadTokens: cacheRead,
                                     cacheWriteTokens: cacheWrite,
                                     updatedAt: now,
                                     finishedAt: finishedAt,
                                     status: status,
                                     modelIds: model.map { [$0] } ?? [],
                                     hasUsageSample: hasSample)
        upsert(entry)

        if entry.isTerminal {
            let row = records.first(where: { $0.runSessionId == runId }) ?? entry
            usageLedgerLogger.info("[UsageLedger] \(row.status) run=\(runId.prefix(8)) in=\(row.inputTokens) out=\(row.outputTokens) cacheRead=\(row.cacheReadTokens) cacheWrite=\(row.cacheWriteTokens) sampled=\(row.hasUsageSample) rows=\(records.count)")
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
