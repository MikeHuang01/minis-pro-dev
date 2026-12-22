//
//  SessionRefreshGate.swift
//  Minis - chat persistence (Agent/Chat)
//
//  R18 P1: the pure, Foundation-only decision layer behind
//  `AIChatViewModel.reloadMessagesFromDB`.
//
//  Problem it removes
//  ==================
//  The old sync refresh ALWAYS paid one full `ChatStore.loadMessages` (every
//  row's `parts_json` and `token_usage` decoded with JSONDecoder, on the main
//  actor) just to learn "did anything change?". When a difference was found it
//  then called `loadSession()`, whose Phase 1 reads and decodes the same body
//  again. So a no-op sync poke cost one full decode batch and a real change
//  cost two.
//
//  This type holds no SQL and no UIKit: it decides from two
//  `SessionMessageFingerprint` values. The store produces them with one cheap
//  aggregate query (COUNT / MAX / SUM over sort_order, updated_at, length of
//  parts_json, and rowid-weighted products), which never materializes or
//  decodes message bodies.
//
//  Two independent signals, on purpose
//  ===================================
//  1. `revision` — a store-wide counter bumped by every message write path in
//     the same place the write commits (append / in-place parts update / delete
//     / delete-after / prune / sort-order repair / remote merge / backup
//     restore / compact-marker and error-info updates). This is the primary,
//     precise signal.
//  2. The content aggregates. These exist so a write path that was missed by
//     the revision bump (or a write performed by a build/process that never
//     bumped it) still forces a reload instead of stranding stale UI. They also
//     let a bump that changed nothing (idempotent append replay, a `markDirty`-
//     style touch) resolve to SKIP instead of a wasted decode batch.
//
//  Decisions are conservative: unknown baseline, remote device sessions and
//  forced pulls reload. Anything else with identical content skips.
//
//  Tests: `MinisTests/Standalone/SessionRefreshGateTests.swift` compiles this
//  file (Foundation only) with a standalone harness — no UIKit, no simulator.
//

import Foundation

// MARK: - Fingerprint

/// Cheap, body-free description of one session's persisted message set.
///
/// Every field is an aggregate the store can compute without reading decoded
/// parts: no `JSONDecoder`, no `String` per row, no `RawMessage` allocation.
struct SessionMessageFingerprint: Equatable, Sendable {
    /// Store-wide monotonic write counter observed for this session. `0` means
    /// "never written since launch / not tracked" and is only comparable to
    /// itself, never to a different session's value.
    var revision: UInt64
    /// Number of rows.
    var messageCount: Int
    /// Highest `sort_order`, or -1 for an empty session.
    var maxSortOrder: Int
    /// Sum of `sort_order + 1`: drops when the oldest rows are pruned.
    var sortOrderSum: Int64
    /// Sum of `updated_at` in whole milliseconds (in-place rewrites, restores
    /// and remote merges all stamp it).
    var updatedAtMilliSum: Int64
    /// Sum of `length(parts_json)` — catches same-length-count text edits.
    var partsLengthSum: Int64
    /// `SUM((rowid + 1) * length(parts_json))`: catches a same-total-length edit
    /// that moved bytes between rows.
    var partsLengthWeighted: Int64
    /// `SUM((rowid + 1) * (sort_order + 1))`: catches a reorder that kept the
    /// row count and the sort_order multiset (a swap of two rows changes this
    /// sum unless the two orders are equal).
    var rowSortOrderProduct: Int64

    static let empty = SessionMessageFingerprint(
        revision: 0,
        messageCount: 0,
        maxSortOrder: -1,
        sortOrderSum: 0,
        updatedAtMilliSum: 0,
        partsLengthSum: 0,
        partsLengthWeighted: 0,
        rowSortOrderProduct: 0
    )

    init(
        revision: UInt64,
        messageCount: Int,
        maxSortOrder: Int,
        sortOrderSum: Int64,
        updatedAtMilliSum: Int64,
        partsLengthSum: Int64,
        partsLengthWeighted: Int64,
        rowSortOrderProduct: Int64
    ) {
        self.revision = revision
        self.messageCount = messageCount
        self.maxSortOrder = maxSortOrder
        self.sortOrderSum = sortOrderSum
        self.updatedAtMilliSum = updatedAtMilliSum
        self.partsLengthSum = partsLengthSum
        self.partsLengthWeighted = partsLengthWeighted
        self.rowSortOrderProduct = rowSortOrderProduct
    }

    /// Same persisted content, ignoring the write counter. A revision that
    /// moved without any content aggregate moving is a no-op write (idempotent
    /// append replay, `bumpMessageUpdatedAt` on a row whose stamp was already
    /// what we wrote, …) and must NOT cost a decode batch.
    func hasSameContent(as other: SessionMessageFingerprint) -> Bool {
        messageCount == other.messageCount
            && maxSortOrder == other.maxSortOrder
            && sortOrderSum == other.sortOrderSum
            && updatedAtMilliSum == other.updatedAtMilliSum
            && partsLengthSum == other.partsLengthSum
            && partsLengthWeighted == other.partsLengthWeighted
            && rowSortOrderProduct == other.rowSortOrderProduct
    }

    /// Test / log helper: a one-line description with no message content.
    var debugSummary: String {
        "rev=\(revision) count=\(messageCount) maxSO=\(maxSortOrder) soSum=\(sortOrderSum) updMs=\(updatedAtMilliSum) partsLen=\(partsLengthSum) partsW=\(partsLengthWeighted) rowSO=\(rowSortOrderProduct)"
    }
}

// MARK: - Decision

/// Why a refresh decided what it did. Logged verbatim in `[ReloadTrace]` so an
/// on-device report can be matched against the unit-test table.
enum SessionRefreshReason: String, Equatable, Sendable {
    /// No baseline recorded yet for this view model (first refresh after a
    /// fresh VM) — must load.
    case initial
    /// The store revision advanced and the content aggregates agree it changed.
    case revisionChanged
    /// Revision unchanged but a content aggregate moved: a write path that did
    /// not bump the revision. Reload anyway (defence in depth).
    case contentDrift
    /// Remote-device sessions read `remote_messages`, which has no revision
    /// counter yet — keep the legacy "probe then load" behaviour for them.
    case remoteSession
    /// Caller explicitly asked (force pull / user reopen).
    case forced
    /// Revision moved but nothing observable changed (idempotent replay).
    case revisionWithoutContentChange
    /// Nothing moved at all.
    case noChange
}

enum SessionRefreshDecision: Equatable, Sendable {
    case reload(SessionRefreshReason)
    case skip(SessionRefreshReason)

    var shouldReload: Bool {
        if case .reload = self { return true }
        return false
    }

    var reason: SessionRefreshReason {
        switch self {
        case .reload(let reason), .skip(let reason): return reason
        }
    }
}

// MARK: - Gate

/// The pure decision table. Keep it side-effect free: the store query and the
/// main-actor re-checks live at the call sites.
enum SessionRefreshGate {

    /// Decide whether the refresh must rebuild the session.
    ///
    /// - Parameters:
    ///   - known: fingerprint recorded when this view model last built its
    ///     representation (nil until a load completed).
    ///   - current: fingerprint just read from the store.
    ///   - isRemoteSession: `remoteDeviceId != nil`. Those sessions are built
    ///     from `remote_messages`, whose writes are not revision-tracked yet.
    ///   - force: explicit user/system pull. Never silently skipped.
    static func decide(
        known: SessionMessageFingerprint?,
        current: SessionMessageFingerprint,
        isRemoteSession: Bool,
        force: Bool = false
    ) -> SessionRefreshDecision {
        if force { return .reload(.forced) }
        if isRemoteSession { return .reload(.remoteSession) }
        guard let known else { return .reload(.initial) }
        if known.revision != current.revision {
            return known.hasSameContent(as: current)
                ? .skip(.revisionWithoutContentChange)
                : .reload(.revisionChanged)
        }
        if !known.hasSameContent(as: current) {
            return .reload(.contentDrift)
        }
        return .skip(.noChange)
    }

    /// Post-`await` re-check. A refresh suspends on the store query and on
    /// `loadSession()`; a session switch, a send, a compaction or a retry
    /// truncation can all land in that window, and the old code's manual
    /// `isProcessing || isCompacting` look at one point was easy to lose during
    /// edits. Everything that must still hold for the result to be applied is
    /// captured in one value so the caller compares once, after the suspension.
    struct AwaitCheckpoint: Equatable, Sendable {
        let sessionId: String?
        let fingerprint: SessionMessageFingerprint
        let isProcessing: Bool
        let isCompacting: Bool
        let isTruncatingForRetry: Bool
    }

    /// True when the in-flight refresh is still allowed to apply its result.
    ///
    /// - Different session id → abandon (the old result would overwrite the
    ///   newly opened chat).
    /// - Busy loop / compaction / retry truncation → abandon and re-arm.
    /// - A newer write arrived while we were waiting → abandon; the next idle
    ///   drain reloads with the newer state.
    static func isStillCurrent(_ checkpoint: AwaitCheckpoint, sessionId: String?, fingerprint: SessionMessageFingerprint) -> Bool {
        guard checkpoint.sessionId == sessionId, sessionId != nil else { return false }
        guard !checkpoint.isProcessing, !checkpoint.isCompacting, !checkpoint.isTruncatingForRetry else { return false }
        return checkpoint.fingerprint == fingerprint
    }

    /// Interrupted, unpersisted assistant content: `canResume` plus a candidate
    /// whose block count exceeds what was committed. Rebuilding from the DB
    /// here would delete that visible content, so the refresh defers.
    static func hasUnpersistedInterruptedContent(canResume: Bool, candidateBlockCount: Int?, committedBlockCount: Int) -> Bool {
        guard canResume, let candidateBlockCount else { return false }
        return candidateBlockCount > committedBlockCount
    }
}