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
import SQLite3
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
    /// R19.6 attribution schema. `1` = legacy delta/subtree-inherited buckets
    /// written through R19.5; `2` = buckets derived from persisted assistant
    /// rows (`messages.model_id` + `messages.token_usage`) keyed by the stable
    /// message id. Missing key decodes as `1` so old ledgers load unchanged.
    var attributionVersion: Int = 1
    /// Schema 2 only: this run's OWN persisted assistant usage per model,
    /// before adding descendant runs. Persisted so ancestor propagation still
    /// works after a relaunch and a corrected attribution replaces the old
    /// bucket set instead of adding to a mis-attributed model.
    var ownModelBuckets: [UsageLedgerModelBucket] = []
    /// Schema 2 only: whether this run's own persisted assistant rows exist
    /// (true even when their measured token counts are zero). nil = legacy.
    var ownHasUsageSample: Bool? = nil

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
         modelBuckets: [UsageLedgerModelBucket] = [],
         attributionVersion: Int = 1,
         ownModelBuckets: [UsageLedgerModelBucket] = [],
         ownHasUsageSample: Bool? = nil) {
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
        self.attributionVersion = max(1, attributionVersion)
        self.ownModelBuckets = ownModelBuckets
        self.ownHasUsageSample = ownHasUsageSample
    }

    private enum CodingKeys: String, CodingKey {
        case parentSessionId, runSessionId, jobId, model
        case inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens
        case updatedAt, finishedAt, status, modelIds, hasUsageSample, modelBuckets
        case attributionVersion, ownModelBuckets, ownHasUsageSample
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
        let decodedVersion = max(1, try c.decodeIfPresent(Int.self, forKey: .attributionVersion) ?? 1)
        let decodedOwn = try c.decodeIfPresent([UsageLedgerModelBucket].self, forKey: .ownModelBuckets) ?? []
        let decodedOwnHasSample = try c.decodeIfPresent(Bool.self, forKey: .ownHasUsageSample)
        var buckets = UsageLedgerPolicy.sanitizedBuckets(decodedBuckets)
        var ownBuckets = UsageLedgerPolicy.sanitizedBuckets(decodedOwn)
        if !hasUsageSample {
            // An unsampled placeholder never carries fabricated buckets.
            buckets = []
            ownBuckets = []
        }
        if decodedVersion >= 2 {
            if buckets.isEmpty, !ownBuckets.isEmpty { buckets = ownBuckets }
            if ownBuckets.isEmpty, decodedOwnHasSample == true, buckets.count == 1 {
                // A schema-2 leaf row whose own key was dropped can still be
                // recovered when it has exactly one bucket and no child mix.
                ownBuckets = buckets
            }
            attributionVersion = 2
            ownHasUsageSample = hasUsageSample ? (decodedOwnHasSample ?? !ownBuckets.isEmpty) : false
            modelBuckets = buckets
            ownModelBuckets = ownBuckets
            let bucketAggregate = UsageLedgerPolicy.sumBuckets(buckets)
            inputTokens = bucketAggregate.input
            outputTokens = bucketAggregate.output
            cacheReadTokens = bucketAggregate.cacheRead
            cacheWriteTokens = bucketAggregate.cacheWrite
        } else {
            attributionVersion = 1
            ownHasUsageSample = nil
            ownModelBuckets = []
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
        }
        let migratedIds = modelIds + buckets.compactMap(\.model) + ownBuckets.compactMap(\.model)
            + (model.map { [$0] } ?? [])
        modelIds = UsageLedgerPolicy.normalizedModelIds(migratedIds)
    }

    /// Every model id observed for the run, de-duplicated in first-seen order.
    /// Legacy rows without `modelIds` derive ids from `model`/buckets.
    var allModelIds: [String] {
        var ids = modelIds
        if let model { ids.append(model) }
        ids.append(contentsOf: modelBuckets.compactMap(\.model))
        ids.append(contentsOf: ownModelBuckets.compactMap(\.model))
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

    /// Add two disjoint bucket lists, summing the same model across runs.
    /// Unlike `sanitizedBuckets` (which resolves duplicate keys inside one
    /// snapshot by max), a parent and its children measured different tokens,
    /// so the same model id must be added.
    static func mergeSummedBuckets(_ lhs: [UsageLedgerModelBucket],
                                   _ rhs: [UsageLedgerModelBucket]) -> [UsageLedgerModelBucket] {
        var out = sanitizedBuckets(lhs)
        for raw in rhs {
            let key = normalizedModelId(raw.model)
            let bucket = UsageLedgerModelBucket(model: key, totals: raw.totals)
            if let index = out.firstIndex(where: { normalizedModelId($0.model) == key }) {
                out[index].add(bucket.totals)
            } else {
                out.append(bucket)
            }
        }
        return out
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
        incoming.attributionVersion = max(1, incoming.attributionVersion)
        incoming.modelBuckets = sanitizedBuckets(incoming.modelBuckets)
        incoming.ownModelBuckets = sanitizedBuckets(incoming.ownModelBuckets)
        if !incoming.hasUsageSample {
            // A placeholder is version-agnostic: it never fabricates buckets.
            incoming.attributionVersion = 1
            incoming.modelBuckets = []
            incoming.ownModelBuckets = []
            incoming.ownHasUsageSample = nil
        } else if incoming.attributionVersion >= 2 {
            if incoming.modelBuckets.isEmpty, !incoming.ownModelBuckets.isEmpty {
                incoming.modelBuckets = incoming.ownModelBuckets
            }
            let aggregate = sumBuckets(incoming.modelBuckets)
            incoming.inputTokens = aggregate.input
            incoming.outputTokens = aggregate.output
            incoming.cacheReadTokens = aggregate.cacheRead
            incoming.cacheWriteTokens = aggregate.cacheWrite
            incoming.ownHasUsageSample = incoming.ownHasUsageSample ?? !incoming.ownModelBuckets.isEmpty
        }

        if let index = entries.firstIndex(where: { $0.runSessionId == incoming.runSessionId }) {
            let old = entries[index]
            var merged = incoming
            let incomingAuthoritative = incoming.attributionVersion >= 2 && incoming.hasUsageSample
            let oldAuthoritative = old.attributionVersion >= 2 && old.hasUsageSample
            var buckets: [UsageLedgerModelBucket]
            var resultAggregate: UsageLedgerTotals
            var ownBuckets = sanitizedBuckets(old.ownModelBuckets)
            var version = max(old.attributionVersion, incoming.attributionVersion)

            if incomingAuthoritative {
                // Persisted assistant rows are the source of truth: replace
                // the whole per-model split so a prior speculative or
                // mis-attributed bucket is corrected instead of grown.
                buckets = sanitizedBuckets(incoming.modelBuckets)
                ownBuckets = sanitizedBuckets(incoming.ownModelBuckets)
                resultAggregate = sumBuckets(buckets)
                version = 2
            } else if oldAuthoritative {
                // A legacy/fallback delta snapshot never rewrites truth that
                // came from persisted rows; it may only refresh metadata.
                buckets = sanitizedBuckets(old.modelBuckets)
                ownBuckets = sanitizedBuckets(old.ownModelBuckets)
                resultAggregate = sumBuckets(buckets)
                version = 2
            } else {
                // v1 path retained verbatim for old ledgers, explicit-bucket
                // exports and the pure-policy compatibility harnesses.
                buckets = sanitizedBuckets(old.modelBuckets)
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
                ownBuckets = []
                version = 1
            }
            merged.attributionVersion = version
            merged.modelBuckets = buckets
            if version >= 2 {
                merged.ownModelBuckets = ownBuckets
                if incomingAuthoritative {
                    merged.ownHasUsageSample = incoming.ownHasUsageSample ?? !ownBuckets.isEmpty
                } else if oldAuthoritative {
                    merged.ownHasUsageSample = old.ownHasUsageSample ?? !ownBuckets.isEmpty
                } else {
                    merged.ownHasUsageSample = false
                }
            } else {
                merged.ownModelBuckets = []
                merged.ownHasUsageSample = nil
            }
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
                    + ownBuckets.compactMap(\.model)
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
            if incoming.attributionVersion >= 2, incoming.hasUsageSample {
                if incoming.modelBuckets.isEmpty, !incoming.ownModelBuckets.isEmpty {
                    incoming.modelBuckets = incoming.ownModelBuckets
                }
                let aggregate = sumBuckets(incoming.modelBuckets)
                incoming.inputTokens = aggregate.input
                incoming.outputTokens = aggregate.output
                incoming.cacheReadTokens = aggregate.cacheRead
                incoming.cacheWriteTokens = aggregate.cacheWrite
                incoming.model = normalizedModelId(incoming.model)
                if incoming.model == nil, incoming.modelBuckets.count == 1 {
                    incoming.model = incoming.modelBuckets[0].model
                }
                incoming.modelIds = normalizedModelIds(incoming.allModelIds)
                entries.append(incoming)
            } else {
                incoming.attributionVersion = 1
                incoming.ownModelBuckets = []
                incoming.ownHasUsageSample = nil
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

    // MARK: - R19.6 persisted-request attribution

    /// One persisted assistant row as attribution input. `messageId` is the
    /// stable request identity: an idempotent replay keeps the same id, and
    /// duplicate input for one id is counted once. `modelId` is trusted only
    /// when `hasModelSnapshot` is true (`messages.model_id` was written by the
    /// turn that produced the row). `tokenUsage` is the row's own usage.
    struct UsageLedgerAssistantRow: Codable, Equatable, Sendable {
        var messageId: String
        var sessionId: String
        var parentSessionId: String?
        var modelId: String?
        var hasModelSnapshot: Bool
        var inputTokens: Int
        var outputTokens: Int
        var cacheReadTokens: Int
        var cacheWriteTokens: Int
        var createdAt: Date
        /// [T-usage-per-request] The model recorded INSIDE `token_usage` by the
        /// request that produced this row (`StoredTokenUsage.modelId`). It comes
        /// from the served entry at request time, so it survives a later model
        /// switch and is the strongest per-request attribution available. nil on
        /// legacy rows written before the field existed.
        var requestModelId: String? = nil
        /// [T-usage-per-request] True only when the row measured exactly one
        /// model request. nil/false on legacy aggregate rows, which may cover
        /// several requests. Optional so this type stays decode-tolerant for
        /// ledgers/tests that predate the key.
        var requestScoped: Bool? = nil

        init(messageId: String, sessionId: String, parentSessionId: String? = nil,
             modelId: String? = nil, hasModelSnapshot: Bool,
             inputTokens: Int = 0, outputTokens: Int = 0,
             cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0,
             createdAt: Date = Date(timeIntervalSince1970: 0),
             requestModelId: String? = nil, requestScoped: Bool? = nil) {
            self.messageId = messageId
            self.sessionId = sessionId
            self.parentSessionId = parentSessionId
            self.modelId = modelId
            self.hasModelSnapshot = hasModelSnapshot
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.createdAt = createdAt
            self.requestModelId = requestModelId
            self.requestScoped = requestScoped
        }
    }

    struct UsageLedgerPersistedUsage: Equatable, Sendable {
        var buckets: [UsageLedgerModelBucket] = []
        var modelIds: [String] = []
        var hasRows: Bool = false

        var totals: UsageLedgerTotals {
            UsageLedgerPolicy.sumBuckets(buckets)
        }
    }

    /// Group one run's persisted assistant rows by the model that actually
    /// produced each row.
    ///
    /// Attribution order, strongest first:
    ///  1. `requestModelId` — written INSIDE `token_usage` by the request that
    ///     produced the row ([T-usage-per-request]). It names the served entry
    ///     at request time, so it is unaffected by a later model switch and is
    ///     the only honest key when one turn spans several models.
    ///  2. `messages.model_id` (`hasModelSnapshot`) — the row-level snapshot for
    ///     rows written before the in-blob id existed. Still per-row, so a turn
    ///     whose every iteration carried this snapshot already splits correctly.
    ///  3. A whole-run single known model, ONLY when every row lacks a per-request
    ///     id and the run knows exactly one model; otherwise the row stays in the
    ///     unattributed (nil) bucket instead of being charged to a newer model.
    /// A missing/zero/negative counter never invents positive usage.
    static func persistedUsage(from rows: [UsageLedgerAssistantRow],
                               knownModels: [String] = []) -> UsageLedgerPersistedUsage {
        var seen = Set<String>()
        var unique: [UsageLedgerAssistantRow] = []
        for row in rows {
            let id = row.messageId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            unique.append(row)
        }
        guard !unique.isEmpty else { return UsageLedgerPersistedUsage() }

        /// Best available model key for one row: the in-blob per-request id
        /// wins, then the row-level `messages.model_id` snapshot.
        func rowModel(_ row: UsageLedgerAssistantRow) -> String? {
            if let scoped = normalizedModelId(row.requestModelId) { return scoped }
            guard row.hasModelSnapshot else { return nil }
            return normalizedModelId(row.modelId)
        }

        let snapshotModels = normalizedModelIds(unique.compactMap { rowModel($0) })
        let known = normalizedModelIds(snapshotModels + normalizedModelIds(knownModels))
        // Only rows with NO per-request/per-row model may borrow the run's single
        // known model; with several models the split stays unknowable.
        let legacyFallback: String? = known.count == 1 ? known.first : nil
        var buckets: [UsageLedgerModelBucket] = []
        var attributedModels: [String] = []
        for row in unique {
            // A row explicitly marked request-scoped but carrying no model id
            // measured a real request whose model we cannot name. Guessing the
            // run's single known model here would re-introduce the very bug this
            // fix removes (a later model absorbing an earlier request), so such a
            // row stays unattributed.
            let key: String? = rowModel(row)
                ?? (row.requestScoped == true ? nil : legacyFallback)
            if let key { attributedModels.append(key) }
            let totals = UsageLedgerTotals(
                input: max(0, row.inputTokens),
                output: max(0, row.outputTokens),
                cacheRead: max(0, row.cacheReadTokens),
                cacheWrite: max(0, row.cacheWriteTokens)
            )
            if totals.isEmpty { continue }
            if let index = buckets.firstIndex(where: { normalizedModelId($0.model) == key }) {
                buckets[index].add(totals)
            } else {
                buckets.append(UsageLedgerModelBucket(model: key, totals: totals))
            }
        }
        return UsageLedgerPersistedUsage(
            buckets: buckets,
            modelIds: normalizedModelIds(snapshotModels + attributedModels),
            hasRows: true
        )
    }

    /// Recompute every schema-2 row's subtree buckets from its own persisted
    /// buckets plus its direct children's already-merged subtrees. A run's
    /// usage is therefore counted once, at the model that produced it, no
    /// matter how deep the sub-agent chain is. Legacy schema-1 rows are left
    /// untouched: their aggregate already includes descendants observed at
    /// write time, so descending into them would double count.
    static func rebuildSubtreeModelBuckets(_ entries: inout [UsageLedgerEntry]) {
        var indexByRun: [String: Int] = [:]
        for (index, entry) in entries.enumerated() where indexByRun[entry.runSessionId] == nil {
            indexByRun[entry.runSessionId] = index
        }
        var children: [String: [String]] = [:]
        for entry in entries {
            guard let parent = entry.parentSessionId, !parent.isEmpty,
                  parent != entry.runSessionId, indexByRun[parent] != nil else { continue }
            children[parent, default: []].append(entry.runSessionId)
        }
        for key in Array(children.keys) { children[key]?.sort() }
        var resolved: [String: [UsageLedgerModelBucket]] = [:]
        var visiting: Set<String> = []
        let runIds = entries.map(\.runSessionId)
        for runId in runIds {
            _ = resolveSubtreeBuckets(runId, entries: &entries,
                                      indexByRun: indexByRun, children: children,
                                      resolved: &resolved, visiting: &visiting)
        }
    }

    private static func resolveSubtreeBuckets(
        _ runId: String,
        entries: inout [UsageLedgerEntry],
        indexByRun: [String: Int],
        children: [String: [String]],
        resolved: inout [String: [UsageLedgerModelBucket]],
        visiting: inout Set<String>
    ) -> [UsageLedgerModelBucket] {
        if let cached = resolved[runId] { return cached }
        guard let index = indexByRun[runId], index < entries.count else { return [] }
        let entry = entries[index]
        guard entry.attributionVersion >= 2 else {
            let legacy = sanitizedBuckets(entry.modelBuckets)
            resolved[runId] = legacy
            return legacy
        }
        // A corrupt parent chain must never recurse forever.
        guard visiting.insert(runId).inserted else { return [] }
        defer { visiting.remove(runId) }

        var buckets = sanitizedBuckets(entry.ownModelBuckets)
        var hasSample = entry.ownHasUsageSample ?? !entry.ownModelBuckets.isEmpty
        for childRunId in children[runId] ?? [] where childRunId != runId {
            let childBuckets = resolveSubtreeBuckets(
                childRunId, entries: &entries, indexByRun: indexByRun,
                children: children, resolved: &resolved, visiting: &visiting
            )
            buckets = mergeSummedBuckets(buckets, childBuckets)
            if let childIndex = indexByRun[childRunId], childIndex < entries.count,
               entries[childIndex].hasUsageSample {
                hasSample = true
            }
        }
        let aggregate = sumBuckets(buckets)
        entries[index].modelBuckets = buckets
        entries[index].inputTokens = aggregate.input
        entries[index].outputTokens = aggregate.output
        entries[index].cacheReadTokens = aggregate.cacheRead
        entries[index].cacheWriteTokens = aggregate.cacheWrite
        entries[index].hasUsageSample = hasSample
        entries[index].modelIds = normalizedModelIds(
            entries[index].modelIds + buckets.compactMap(\.model)
                + (entries[index].model.map { [$0] } ?? [])
        )
        resolved[runId] = buckets
        return buckets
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
    /// Monotonic order for asynchronous reads of persisted assistant rows.
    /// An older query result may never replace a newer schema-2 bucket set.
    private var reconcileSeq = 0
    private var appliedReconcileSeq: [String: Int] = [:]
    private var reconcileRetryCount = 0
    /// Launch replay applies every persisted session in one batch and
    /// rebuilds/flushes once, so a large child-session history cannot cause
    /// one subtree pass and one JSON write per session.
    private var batchReconciling = false
    private var batchReconcileBefore: [UsageLedgerEntry] = []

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
        // After a protected-data locked launch, minis.db becomes readable only
        // when the device unlocks again. Retry persisted-row replay then.
        observers.append(center.addObserver(forName: ProtectedDataGate.didOpen, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reconcileAllPersisted() }
        })
        // R19.6: rebuild per-model attribution from persisted assistant rows
        // after a relaunch/crash so a ledger loaded from the previous process
        // (including a schema-1 row inherited from R19.5) converges to the
        // model that actually served each row.
        reconcileAllPersisted()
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
        if let child { job.modelIdentity?.merge(child.lastEffectiveModel) }
        record(job: job, child: child, status: job.state.rawValue, finishedAt: nil, flushNow: flushNow)
    }

    /// Explicit terminal hook called by AgentJobRegistry.finish after the
    /// registry state and model identity are final. The notification observer
    /// still fires, but skips a run already closed here.
    func recordRunFinish(_ job: AgentJob) {
        guard let runId = job.runSessionId, !runId.isEmpty else { return }
        let child = ViewModelCache.shared.get(for: runId)
        if let child { job.modelIdentity?.merge(child.lastEffectiveModel) }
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
        if let job = AgentJobRegistry.shared.jobs.values.first(where: { $0.runSessionId == sessionId }),
           job.state == .running || job.state == .pending {
            let child = ViewModelCache.shared.get(for: sessionId)
            record(job: job, child: child, status: job.state.rawValue, finishedAt: nil)
            return
        }
        // R19.6: a late assistant response may persist after the job already
        // reached a terminal state (cancel/finish raced the stream). Re-read
        // persisted rows for any known run so late old-model usage is added
        // to its own bucket without touching terminal status. A deleted run
        // is stopped by the tombstones inside the reconcile path.
        if records.contains(where: { $0.runSessionId == sessionId }) {
            schedulePersistedReconcile(runSessionId: sessionId)
        }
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
        let parentSessionId = job.target.parentSessionId
        if isTombstoned(runId: runId, parentSessionId: parentSessionId) { return }
        if let child { job.modelIdentity?.merge(child.lastEffectiveModel) }
        let identity = job.modelIdentity
        let model = identity?.effectiveModel ?? identity?.resolvedModelId
            ?? child?.lastEffectiveModel?.modelId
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
        let entry = UsageLedgerEntry(parentSessionId: parentSessionId,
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
        // The persisted assistant rows are authoritative for per-model split
        // and recursive descendant attribution. The synchronous write above
        // remains the placeholder/live fallback for an in-flight run whose
        // row has not been persisted yet.
        schedulePersistedReconcile(runSessionId: runId)

        if entry.isTerminal {
            let row = records.first(where: { $0.runSessionId == runId }) ?? entry
            usageLedgerLogger.info("[UsageLedger] \(row.status) run=\(runId.prefix(8)) in=\(row.inputTokens) out=\(row.outputTokens) cacheRead=\(row.cacheReadTokens) cacheWrite=\(row.cacheWriteTokens) sampled=\(row.hasUsageSample) rows=\(records.count)")
        }
    }

    // MARK: - Persisted request attribution (R19.6)

    /// Tombstone lookup that follows the live job parent chain as well as
    /// the ledger's own removed run ids. A grandchild finish racing its
    /// parent's deletion must see the deletion of an ancestor even if no
    /// descendant row existed when `removeSession` ran.
    private func isTombstoned(runId: String, parentSessionId: String?) -> Bool {
        if removedRunIds.contains(runId) { return true }
        var parent = parentSessionId
        var seen = Set<String>()
        while let p = parent, !p.isEmpty, seen.insert(p).inserted {
            if removedSessionIds.contains(p) || removedRunIds.contains(p) { return true }
            if let parentJob = AgentJobRegistry.shared.jobs.values.first(where: { $0.runSessionId == p }) {
                parent = parentJob.target.parentSessionId
            } else {
                parent = nil
            }
        }
        return false
    }

    private func schedulePersistedReconcile(runSessionId: String, allowEmptyUpgrade: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reconcileSeq += 1
            let token = self.reconcileSeq
            guard let rows = await ChatStore.shared.usageLedgerAssistantRows(runSessionId: runSessionId) else { return }
            self.applyPersistedRows(rows, for: runSessionId, token: token, allowEmptyUpgrade: allowEmptyUpgrade)
        }
    }

    /// Replay persisted usage rows for every child run after a relaunch. Runs
    /// with a ledger row keep their recorded state; a child session that has
    /// persisted assistant usage but no ledger row (crash between the DB
    /// write and the ledger hook, or an old build that never wrote one) is
    /// reconstructed from `sessions.parent_session_id` and its message rows.
    private func reconcileAllPersisted() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reconcileSeq += 1
            let token = self.reconcileSeq
            guard let rows = await ChatStore.shared.usageLedgerAssistantRows() else {
                self.scheduleReconcileAllRetry()
                return
            }
            self.reconcileRetryCount = 0
            let grouped = Dictionary(grouping: rows, by: \.sessionId)
            self.batchReconciling = true
            self.batchReconcileBefore = self.records
            for sessionId in grouped.keys.sorted() {
                guard let group = grouped[sessionId], !group.isEmpty else { continue }
                self.applyPersistedRows(group, for: sessionId, token: token, allowEmptyUpgrade: false)
            }
            self.batchReconciling = false
            let before = self.batchReconcileBefore
            self.batchReconcileBefore = []
            UsageLedgerPolicy.rebuildSubtreeModelBuckets(&self.records)
            self.propagateReconcileChange(before: before, now: Date(), upgradeAncestors: false)
            self.upgradeLegacyAncestorsOfV2()
        }
    }

    /// The store can be constructed before minis.db is readable (protected
    /// data / foreground restore). Retry a few times with a bounded backoff
    /// so crash replay converges without touching the DB on the main thread.
    private func scheduleReconcileAllRetry() {
        guard reconcileRetryCount < 12 else { return }
        reconcileRetryCount += 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            self.reconcileAllPersisted()
        }
    }

    /// A schema-1 ancestor row stored an aggregate that included descendants
    /// without per-producer attribution. Once a schema-2 descendant exists,
    /// re-read that ancestor's own persisted rows (or record a measured empty
    /// own set) and let `rebuildSubtreeModelBuckets` sum the children again.
    private func upgradeLegacyAncestorsOfV2() {
        var parentIds = Set<String>()
        for entry in records where entry.attributionVersion >= 2 {
            if let parent = entry.parentSessionId, !parent.isEmpty { parentIds.insert(parent) }
        }
        for parent in parentIds.sorted() {
            guard let entry = records.first(where: { $0.runSessionId == parent }),
                  entry.attributionVersion < 2 else { continue }
            schedulePersistedReconcile(runSessionId: parent, allowEmptyUpgrade: true)
        }
    }

    private func applyPersistedRows(_ rows: [UsageLedgerPolicy.UsageLedgerAssistantRow],
                                    for runId: String, token: Int,
                                    allowEmptyUpgrade: Bool) {
        if removedRunIds.contains(runId) { return }
        if let applied = appliedReconcileSeq[runId], token < applied { return }
        guard !runId.isEmpty else { return }
        let existingIndex = records.firstIndex(where: { $0.runSessionId == runId })
        let existing = existingIndex.map { records[$0] }
        let anyJob = AgentJobRegistry.shared.jobs.values.first(where: { $0.runSessionId == runId })
        let liveJob = anyJob.flatMap { ($0.state == .running || $0.state == .pending) ? $0 : nil }
        let row = rows.first
        let parent = existing?.parentSessionId ?? liveJob?.target.parentSessionId
            ?? anyJob?.target.parentSessionId ?? row?.parentSessionId
        if isTombstoned(runId: runId, parentSessionId: parent) { return }

        var known = existing?.allModelIds ?? []
        if let identity = anyJob?.modelIdentity {
            known += [identity.effectiveModel ?? "", identity.resolvedModelId ?? ""]
        }
        let usage = UsageLedgerPolicy.persistedUsage(from: rows, knownModels: known)
        let now = Date()

        if let index = existingIndex {
            let current = records[index]
            if !usage.hasRows {
                // A successful empty query may only upgrade a legacy ancestor
                // that has a schema-2 descendant. Never wipe an already
                // authoritative row on a transiently empty read.
                if !allowEmptyUpgrade || current.attributionVersion >= 2 { return }
            }
            var candidate = current
            candidate.attributionVersion = 2
            candidate.ownModelBuckets = usage.buckets
            candidate.ownHasUsageSample = usage.hasRows
            candidate.modelBuckets = usage.buckets
            candidate.hasUsageSample = usage.hasRows
            candidate.modelIds = UsageLedgerPolicy.normalizedModelIds(current.allModelIds + usage.modelIds)
            // Primary id follows the latest persisted row's configured model
            // (the same id namespace as the buckets), not an API-reported
            // response name that would not match totals(forModel:).
            if let lastModel = usage.modelIds.last {
                candidate.model = lastModel
            } else if let existingModel = UsageLedgerPolicy.normalizedModelId(current.model) {
                candidate.model = existingModel
            }
            let aggregate = UsageLedgerPolicy.sumBuckets(usage.buckets)
            candidate.inputTokens = aggregate.input
            candidate.outputTokens = aggregate.output
            candidate.cacheReadTokens = aggregate.cacheRead
            candidate.cacheWriteTokens = aggregate.cacheWrite
            if candidate == current {
                appliedReconcileSeq[runId] = max(appliedReconcileSeq[runId] ?? 0, token)
                return
            }
            let before = records
            records[index] = candidate
            appliedReconcileSeq[runId] = max(appliedReconcileSeq[runId] ?? 0, token)
            if batchReconciling { return }
            UsageLedgerPolicy.rebuildSubtreeModelBuckets(&records)
            propagateReconcileChange(before: before, now: now)
            return
        }

        // No ledger row yet. Only a child run session becomes a ledger row;
        // a top-level session's own messages are never folded into a parent.
        guard usage.hasRows else { return }
        guard let parentSessionId = liveJob?.target.parentSessionId
            ?? anyJob?.target.parentSessionId ?? row?.parentSessionId,
              !parentSessionId.isEmpty else { return }
        let status = liveJob?.state.rawValue ?? anyJob?.state.rawValue ?? "done"
        let terminal = status != "running" && status != "pending"
        let finishedAt: Date? = anyJob?.finishedAt
            ?? (terminal ? (rows.map(\.createdAt).max() ?? now) : nil)
        let model = usage.modelIds.last
            ?? anyJob?.modelIdentity?.effectiveModel
            ?? anyJob?.modelIdentity?.resolvedModelId
        let aggregate = usage.totals
        let entry = UsageLedgerEntry(
            parentSessionId: parentSessionId,
            runSessionId: runId,
            jobId: anyJob?.id ?? "",
            model: model,
            inputTokens: aggregate.input,
            outputTokens: aggregate.output,
            cacheReadTokens: aggregate.cacheRead,
            cacheWriteTokens: aggregate.cacheWrite,
            updatedAt: now,
            finishedAt: finishedAt,
            status: status,
            modelIds: usage.modelIds,
            hasUsageSample: true,
            modelBuckets: usage.buckets,
            attributionVersion: 2,
            ownModelBuckets: usage.buckets,
            ownHasUsageSample: true
        )
        let before = records
        records.append(entry)
        UsageLedgerPolicy.trim(&records, capacity: Self.capacity)
        appliedReconcileSeq[runId] = max(appliedReconcileSeq[runId] ?? 0, token)
        if batchReconciling { return }
        UsageLedgerPolicy.rebuildSubtreeModelBuckets(&records)
        propagateReconcileChange(before: before, now: now)
    }

    private func propagateReconcileChange(before: [UsageLedgerEntry], now: Date,
                                          upgradeAncestors: Bool = true) {
        if batchReconciling { return }
        var changed = false
        for index in records.indices {
            let old = before.first(where: { $0.runSessionId == records[index].runSessionId })
            if old != records[index] {
                if records[index].updatedAt < now { records[index].updatedAt = now }
                changed = true
            }
        }
        guard changed else { return }
        flush()
        if upgradeAncestors { upgradeLegacyAncestorsOfV2() }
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

/// Narrow read-only view of persisted assistant usage rows for the ledger.
/// Kept in this file so the attribution owner also owns its query contract.
/// Returns nil when SQLite cannot serve the query (closed DB, prepare
/// failure) so callers never mistake "database unavailable" for "this run
/// has no usage". Every returned row is an assistant message with a stored
/// `token_usage`; `model_id` is trusted only when the column itself is
/// non-empty (a turn persisted its attribution snapshot).
extension ChatStore {
    func usageLedgerAssistantRows(runSessionId: String? = nil) -> [UsageLedgerPolicy.UsageLedgerAssistantRow]? {
        guard let db else { return nil }
        var sql = """
            SELECT m.id, m.session_id, m.model_id, m.token_usage, m.created_at, s.parent_session_id
            FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
            WHERE m.role = 'assistant' AND m.token_usage IS NOT NULL
            """
        if runSessionId != nil { sql += " AND m.session_id = ?" }
        sql += " ORDER BY m.created_at ASC, m.id ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            usageLedgerLogger.error("[UsageLedger] persisted usage query failed to prepare")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        if let runSessionId, !runSessionId.isEmpty {
            sqlite3_bind_text(stmt, 1, (runSessionId as NSString).utf8String, -1, nil)
        }
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }
        var rows: [UsageLedgerPolicy.UsageLedgerAssistantRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = text(0), let sessionId = text(1),
                  let usageText = text(3),
                  let usageData = usageText.data(using: .utf8),
                  let usage = try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData) else { continue }
            let rawModel = text(2)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSnapshot = rawModel?.isEmpty == false
            rows.append(UsageLedgerPolicy.UsageLedgerAssistantRow(
                messageId: id,
                sessionId: sessionId,
                parentSessionId: text(5),
                modelId: hasSnapshot ? rawModel : nil,
                hasModelSnapshot: hasSnapshot,
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                cacheReadTokens: usage.cacheReadTokens,
                cacheWriteTokens: usage.cacheCreationTokens,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                // [T-usage-per-request] The served model id stored inside the
                // usage blob by the request that produced this row, and whether
                // that row measured a single request. Both nil/false on legacy
                // rows, which fall back to the message-level snapshot.
                requestModelId: usage.modelId,
                requestScoped: usage.requestScoped
            ))
        }
        return rows
    }
}
