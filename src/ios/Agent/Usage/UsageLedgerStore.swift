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
//  Capture: AgentJobRegistry calls the explicit start/finish hooks in this
//  store at `markRunning`, `recordFire` and `finish`, so every run gets a
//  placeholder row (and a start row is flushed immediately, surviving a kill)
//  even when no message or view model is ever observed. The existing
//  `.agentJobDidFinish`, `.sessionDidUpdate` and `.sessionAgentLoopDidEnd`
//  observers plus the activity-tracker subscriptions remain as snapshot
//  refreshes/backstops for long-running runs. It reads the live child view
//  model while it is still in `ViewModelCache`. Call
//  `UsageLedgerStore.shared.installObservers()` once at launch.
//

import Combine
import Foundation
import os.log

private let usageLedgerLogger = AppLogger(category: "UsageLedger")

/// Four additive token buckets, with the same meaning as `sessionTokenStats`.
struct UsageLedgerTotals: Codable, Equatable, Sendable {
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

/// One model's cumulative share of a run's usage. Snapshot deltas are added
/// to the model observed at that snapshot, so a run that switches models keeps
/// separate buckets that sum to the run aggregate without double-counting.
struct UsageLedgerModelBucket: Codable, Equatable, Sendable {
    /// nil = the run had no known model id (or came from an ambiguous legacy
    /// row whose single aggregate cannot be attributed honestly).
    var model: String?
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0

    init(model: String?, inputTokens: Int = 0, outputTokens: Int = 0,
         cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    init(model: String?, totals: UsageLedgerTotals) {
        self.init(model: model,
                  inputTokens: totals.input, outputTokens: totals.output,
                  cacheReadTokens: totals.cacheRead, cacheWriteTokens: totals.cacheWrite)
    }

    var totals: UsageLedgerTotals {
        UsageLedgerTotals(input: max(0, inputTokens), output: max(0, outputTokens),
                          cacheRead: max(0, cacheReadTokens), cacheWrite: max(0, cacheWriteTokens))
    }

    mutating func add(_ delta: UsageLedgerTotals) {
        clamp()
        inputTokens += max(0, delta.input)
        outputTokens += max(0, delta.output)
        cacheReadTokens += max(0, delta.cacheRead)
        cacheWriteTokens += max(0, delta.cacheWrite)
    }

    mutating func mergeMax(_ other: UsageLedgerModelBucket) {
        clamp()
        inputTokens = max(inputTokens, max(0, other.inputTokens))
        outputTokens = max(outputTokens, max(0, other.outputTokens))
        cacheReadTokens = max(cacheReadTokens, max(0, other.cacheReadTokens))
        cacheWriteTokens = max(cacheWriteTokens, max(0, other.cacheWriteTokens))
    }

    private mutating func clamp() {
        inputTokens = max(0, inputTokens)
        outputTokens = max(0, outputTokens)
        cacheReadTokens = max(0, cacheReadTokens)
        cacheWriteTokens = max(0, cacheWriteTokens)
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
    /// Per-model cumulative buckets. Their sum always equals the top-level
    /// aggregate fields above; a legacy row without this key is migrated on
    /// decode. Runtime snapshots may omit it and let the policy attribute the
    /// delta to the model observed on that snapshot.
    var modelBuckets: [UsageLedgerModelBucket] = []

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
         hasUsageSample: Bool = true,
         modelBuckets: [UsageLedgerModelBucket] = []) {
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
        self.modelBuckets = modelBuckets
    }

    private enum CodingKeys: String, CodingKey {
        case parentSessionId, runSessionId, jobId, model
        case inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens
        case updatedAt, finishedAt, status, modelIds, hasUsageSample, modelBuckets
    }

    /// Explicit decoder so ledgers written before R19.4 (`modelIds` /
    /// `hasUsageSample`) and before R19.5 (`modelBuckets`) still load, migrate
    /// honestly and keep counting.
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
        let decodedBuckets = try c.decodeIfPresent([UsageLedgerModelBucket].self, forKey: .modelBuckets) ?? []
        var buckets = UsageLedgerPolicy.sanitizedBuckets(decodedBuckets)
        if !hasUsageSample { buckets = [] }
        if buckets.isEmpty, hasUsageSample {
            let aggregate = UsageLedgerTotals(input: max(0, inputTokens), output: max(0, outputTokens),
                                               cacheRead: max(0, cacheReadTokens),
                                               cacheWrite: max(0, cacheWriteTokens))
            if !aggregate.isEmpty {
                // Pre-R19.5 rows only had one aggregate. One observed model (or
                // a single primary) can be attributed safely; several ids
                // mean the split is unknowable, so keep it unattributed (nil)
                // instead of charging the whole run to the latest model.
                let known = UsageLedgerPolicy.normalizedModelIds(modelIds + (model.map { [$0] } ?? []))
                let ambiguous = known.count > 1
                let key: String? = ambiguous ? nil : (UsageLedgerPolicy.normalizedModelId(model) ?? known.first)
                buckets = [UsageLedgerModelBucket(model: key, totals: aggregate)]
            }
        }
        modelBuckets = buckets
        let bucketAggregate = UsageLedgerPolicy.sumBuckets(buckets)
        if !buckets.isEmpty || !hasUsageSample {
            inputTokens = bucketAggregate.input
            outputTokens = bucketAggregate.output
            cacheReadTokens = bucketAggregate.cacheRead
            cacheWriteTokens = bucketAggregate.cacheWrite
        } else {
            inputTokens = max(0, inputTokens)
            outputTokens = max(0, outputTokens)
            cacheReadTokens = max(0, cacheReadTokens)
            cacheWriteTokens = max(0, cacheWriteTokens)
        }
        let migratedIds = modelIds + buckets.compactMap(\.model)
            + (model.map { [$0] } ?? [])
        modelIds = UsageLedgerPolicy.normalizedModelIds(migratedIds)
    }

    /// Every model id observed for the run, de-duplicated in first-seen order.
    /// Legacy rows without `modelIds` derive ids from `model`/buckets.
    var allModelIds: [String] {
        var ids = modelIds
        if let model { ids.append(model) }
        ids.append(contentsOf: modelBuckets.compactMap(\.model))
        return UsageLedgerPolicy.normalizedModelIds(ids)
    }

    var isTerminal: Bool {
        switch status {
        case "done", "completed", "cancelled", "failed", "timeout": return true
        default: return false
        }
    }

    var totals: UsageLedgerTotals {
        if !modelBuckets.isEmpty { return UsageLedgerPolicy.sumBuckets(modelBuckets) }
        return UsageLedgerTotals(input: max(0, inputTokens), output: max(0, outputTokens),
                                 cacheRead: max(0, cacheReadTokens), cacheWrite: max(0, cacheWriteTokens))
    }

    /// Sum of one model's buckets; nil asks for the unattributed bucket.
    func totals(forModel model: String?) -> UsageLedgerTotals {
        let key = UsageLedgerPolicy.normalizedModelId(model)
        return UsageLedgerPolicy.sumBuckets(modelBuckets.filter {
            UsageLedgerPolicy.normalizedModelId($0.model) == key
        })
    }
}

// BEGIN UsageLedgerPolicy
/// Pure, Foundation-only merge/sum rules behind `UsageLedgerStore`. Kept in
/// one marker-delimited block so the standalone harness can compile and
/// execute the shipping code without UIKit or the rest of the app.
enum UsageLedgerPolicy {
    /// A row with per-model buckets is roughly 300 bytes of JSON; 2000 rows
    /// stay well under 1 MB.
    static let defaultCapacity = 2000

    static func normalizedModelId(_ model: String?) -> String? {
        guard let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Trim empty ids and keep first-seen order without duplicates.
    static func normalizedModelIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in ids {
            guard let id = normalizedModelId(raw), seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    /// Clamp buckets, merge duplicate model entries by per-bucket max and fold
    /// empty model ids into the unattributed (nil) bucket.
    static func sanitizedBuckets(_ buckets: [UsageLedgerModelBucket]) -> [UsageLedgerModelBucket] {
        var out: [UsageLedgerModelBucket] = []
        for raw in buckets {
            let key = normalizedModelId(raw.model)
            let clamped = UsageLedgerModelBucket(model: key, totals: raw.totals)
            if let index = out.firstIndex(where: { normalizedModelId($0.model) == key }) {
                out[index].mergeMax(clamped)
            } else {
                out.append(clamped)
            }
        }
        return out
    }

    static func sumBuckets(_ buckets: [UsageLedgerModelBucket]) -> UsageLedgerTotals {
        var sum = UsageLedgerTotals.zero
        for bucket in buckets { sum.add(bucket.totals) }
        return sum
    }

    private static func maxTotals(_ lhs: UsageLedgerTotals, _ rhs: UsageLedgerTotals) -> UsageLedgerTotals {
        UsageLedgerTotals(input: max(lhs.input, rhs.input), output: max(lhs.output, rhs.output),
                          cacheRead: max(lhs.cacheRead, rhs.cacheRead),
                          cacheWrite: max(lhs.cacheWrite, rhs.cacheWrite))
    }

    private static func deltaTotals(_ target: UsageLedgerTotals, _ old: UsageLedgerTotals) -> UsageLedgerTotals {
        UsageLedgerTotals(input: max(0, target.input - old.input),
                          output: max(0, target.output - old.output),
                          cacheRead: max(0, target.cacheRead - old.cacheRead),
                          cacheWrite: max(0, target.cacheWrite - old.cacheWrite))
    }

    /// Merge `incoming` into `entries` by `runSessionId`.
    ///
    ///  - Repeated terminal writes for one run replace the same row: summing
    ///    the ledger can never double-count.
    ///  - A late non-terminal snapshot never downgrades a terminal row.
    ///  - The run aggregate per bucket only moves up. The delta since the last
    ///    observed aggregate is added to the model reported by this snapshot,
    ///    so model A's 100 tokens + a later B snapshot total 150 yields
    ///    A=100, B=50 and an aggregate of 150 (never 250).
    ///  - An incoming snapshot that already carries explicit `modelBuckets`
    ///    (a decoded/exported row) merges per model by max instead.
    ///  - Model ids are unioned across snapshots, buckets and the primary id.
    ///  - A placeholder written before any live sample (`hasUsageSample ==
    ///    false`) contributes no token delta and never clears a later real
    ///    sample's flag or counters.
    static func upsert(_ incoming: UsageLedgerEntry, into entries: inout [UsageLedgerEntry],
                       capacity: Int = defaultCapacity) {
        var incoming = incoming
        incoming.inputTokens = max(0, incoming.inputTokens)
        incoming.outputTokens = max(0, incoming.outputTokens)
        incoming.cacheReadTokens = max(0, incoming.cacheReadTokens)
        incoming.cacheWriteTokens = max(0, incoming.cacheWriteTokens)
        incoming.modelBuckets = sanitizedBuckets(incoming.modelBuckets)
        if !incoming.hasUsageSample { incoming.modelBuckets = [] }

        if let index = entries.firstIndex(where: { $0.runSessionId == incoming.runSessionId }) {
            let old = entries[index]
            var merged = incoming

            // Old buckets are authoritative. A legacy row constructed without
            // buckets migrates its aggregate honestly: one known model (or an
            // explicit primary) can take it; multiple ids leave it unattributed.
            var buckets = sanitizedBuckets(old.modelBuckets)
            if buckets.isEmpty {
                let legacyAggregate = old.totals
                if !legacyAggregate.isEmpty {
                    let known = old.allModelIds
                    let ambiguous = known.count > 1
                    let key: String? = ambiguous ? nil : (normalizedModelId(old.model) ?? known.first)
                    buckets = [UsageLedgerModelBucket(model: key, totals: legacyAggregate)]
                }
            }
            let oldAggregate = sumBuckets(buckets)
            let incomingAggregate = incoming.hasUsageSample ? incoming.totals : .zero
            var resultAggregate: UsageLedgerTotals

            if incoming.hasUsageSample, !incoming.modelBuckets.isEmpty {
                // Explicit per-model snapshot: union by model with max per
                // bucket. Nothing is re-attributed or added twice.
                for bucket in incoming.modelBuckets {
                    if let bucketIndex = buckets.firstIndex(where: {
                        normalizedModelId($0.model) == normalizedModelId(bucket.model)
                    }) {
                        buckets[bucketIndex].mergeMax(bucket)
                    } else {
                        buckets.append(bucket)
                    }
                }
                resultAggregate = sumBuckets(buckets)
            } else {
                let targetAggregate = maxTotals(oldAggregate, incomingAggregate)
                let delta = deltaTotals(targetAggregate, oldAggregate)
                if !delta.isEmpty {
                    let observedModel = normalizedModelId(incoming.model) ?? normalizedModelId(old.model)
                    if let bucketIndex = buckets.firstIndex(where: {
                        normalizedModelId($0.model) == observedModel
                    }) {
                        buckets[bucketIndex].add(delta)
                    } else {
                        buckets.append(UsageLedgerModelBucket(model: observedModel, totals: delta))
                    }
                }
                resultAggregate = sumBuckets(buckets)
            }
            merged.modelBuckets = buckets
            merged.inputTokens = resultAggregate.input
            merged.outputTokens = resultAggregate.output
            merged.cacheReadTokens = resultAggregate.cacheRead
            merged.cacheWriteTokens = resultAggregate.cacheWrite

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
            merged.model = normalizedModelId(merged.model)
            merged.modelIds = normalizedModelIds(
                old.allModelIds + incoming.allModelIds + buckets.compactMap(\.model)
            )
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
            if incoming.modelBuckets.isEmpty, incoming.hasUsageSample {
                let aggregate = incoming.totals
                if !aggregate.isEmpty {
                    let key = normalizedModelId(incoming.model)
                    incoming.modelBuckets = [UsageLedgerModelBucket(model: key, totals: aggregate)]
                }
            }
            if incoming.modelBuckets.isEmpty {
                // Never persist fabricated numbers on an unsampled placeholder.
                incoming.inputTokens = 0
                incoming.outputTokens = 0
                incoming.cacheReadTokens = 0
                incoming.cacheWriteTokens = 0
            } else {
                let aggregate = sumBuckets(incoming.modelBuckets)
                incoming.inputTokens = aggregate.input
                incoming.outputTokens = aggregate.output
                incoming.cacheReadTokens = aggregate.cacheRead
                incoming.cacheWriteTokens = aggregate.cacheWrite
                if incoming.model == nil, incoming.modelBuckets.count == 1 {
                    incoming.model = incoming.modelBuckets[0].model
                }
            }
            incoming.model = normalizedModelId(incoming.model)
            incoming.modelIds = normalizedModelIds(incoming.allModelIds)
            entries.append(incoming)
        }
        trim(&entries, capacity: capacity)
    }

    /// Every run id that belongs to `sessionId`'s deletion tree: the session
    /// itself plus descendant runs to a fixed point (by `parentSessionId`).
    /// Used both for pruning and for the in-memory tombstone that stops a
    /// concurrently-cancelling job from re-creating a deleted row.
    static func removedSessionIds(_ sessionId: String, in entries: [UsageLedgerEntry]) -> Set<String> {
        guard !sessionId.isEmpty else { return [] }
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
        return deleted
    }

    /// Drop a deleted session and every run nested under it. Any row whose
    /// `runSessionId` is in the deletion tree (or whose parent is the deleted
    /// session) is removed, so a parent deletion never leaves orphan
    /// descendant usage summable under a dead id.
    static func removeSession(_ sessionId: String, from entries: inout [UsageLedgerEntry]) {
        let deleted = removedSessionIds(sessionId, in: entries)
        guard !deleted.isEmpty else { return }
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
    /// Session/run ids deleted in this process. A deletion and the async
    /// cancellation of its live jobs can be scheduled in either order; the
    /// tombstone ensures a late terminal hook never resurrects a pruned row.
    private var removedSessionIds: Set<String> = []
    private var removedRunIds: Set<String> = []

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
    /// write without duplicating the merge rules. `flushNow` is used by the
    /// run-start hook so a kill immediately after starting still leaves the
    /// placeholder on disk.
    func upsert(_ entry: UsageLedgerEntry, flushNow: Bool = false) {
        UsageLedgerPolicy.upsert(entry, into: &records, capacity: Self.capacity)
        if entry.isTerminal || flushNow {
            flush()
        } else {
            scheduleFlush()
        }
    }

    /// Explicit run-start hook called by AgentJobRegistry at `markRunning` and
    /// on a successful scheduled `recordFire`. Creates/refreshes the row from
    /// the registry job even if no VM/message/observer signal arrives, and
    /// persists immediately so an interrupted/killed run still has its row.
    func recordRunStart(_ job: AgentJob, flushNow: Bool = true) {
        guard let runId = job.runSessionId, !runId.isEmpty else { return }
        let child = ViewModelCache.shared.get(for: runId)
        record(job: job, child: child, status: job.state.rawValue, finishedAt: nil, flushNow: flushNow)
    }

    /// Explicit terminal hook called by AgentJobRegistry.finish after the
    /// registry state and model identity are final. The notification observer
    /// still fires, but skips a run already closed here.
    func recordRunFinish(_ job: AgentJob) {
        guard let runId = job.runSessionId, !runId.isEmpty else { return }
        let child = ViewModelCache.shared.get(for: runId)
        record(job: job, child: child, status: job.state.rawValue,
               finishedAt: job.finishedAt ?? Date(), flushNow: true)
    }

    /// Drop every ledger row owned by a deleted session: rows for child runs
    /// parented to it and any row whose run session is the id itself (plus
    /// nested descendants). Persists immediately so a deleted conversation's
    /// usage cannot come back after relaunch. Callers live in ChatStore's
    /// session-deletion funnel, which is outside this store's file scope.
    func removeSession(sessionId: String) {
        let before = records.count
        let removed = UsageLedgerPolicy.removedSessionIds(sessionId, in: records)
        removedSessionIds.insert(sessionId)
        removedRunIds.formUnion(removed)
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
        if records.first(where: { $0.runSessionId == runId })?.isTerminal == true { return }
        let child = ViewModelCache.shared.get(for: runId)
        record(job: job, child: child, status: job.state.rawValue,
               finishedAt: job.finishedAt ?? Date())
    }

    private func record(job: AgentJob, child: AIChatViewModel?, status: String,
                        finishedAt: Date?, flushNow: Bool = false) {
        guard let runId = job.runSessionId, !runId.isEmpty else { return }
        if removedRunIds.contains(runId) { return }
        if let parent = job.target.parentSessionId, removedSessionIds.contains(parent) { return }
        let identity = job.modelIdentity
        let model = identity?.effectiveModel ?? identity?.resolvedModelId
        let now = Date()

        // `child.sessionTokenStats` is the aggregate for that run: the child's
        // own counters plus any persisted grandchild rows. Storing the aggregate
        // keeps nested sub-agents visible in the top-level parent without the
        // parent also summing the grandchild rows (their parent is the child).
        // Without a resident VM the run's usage is unknown: pass zero buckets
        // and `hasUsageSample == false` (the policy keeps any earlier sampled
        // buckets and only clears the flag on a real sample), so a missing
        // view model is never reported as a measured zero.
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
        upsert(entry, flushNow: flushNow)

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
