import Foundation

// R18 P2 / R19.2 P2 (Foundation-only, compiled into the app and the standalone
// harness): pure policies for committing a prepared display history, for the
// in-memory row window, AND for the real database keyset page read added in
// R19.2. Nothing here touches ChatMessage / UIKit / the database.
//
// R19.2: `DisplayHistoryCursor` + `DisplayHistoryPagePolicy` are the DB paging
// half. They are deliberately Foundation-only so the standalone gate can
// exercise every boundary decision without a simulator.

/// Identity of ONE display-history preparation started for a session load.
struct DisplayHistoryLoadToken: Equatable, Sendable {
    let sessionId: String
    let generation: UInt64
}

/// Commit gate for a prepared display/model snapshot.
///
/// The expensive conversion runs off the main thread while the main thread
/// keeps serving the UI. While it is in flight the session can be switched,
/// reloaded, compacted, truncated for retry or start a send. A prepared
/// snapshot may only be committed when ALL of these still hold:
///   * the session id it was prepared for is still the VM's session id;
///   * no newer load began (generation unchanged);
///   * the body-free DB fingerprint is unchanged (no completed write landed);
///   * the VM is not processing / compacting / truncating.
/// The model history is never shortened to make this check cheaper: the
/// fingerprint is body-free (P1) and every row is still prepared in full.
enum DisplayHistoryCommitPolicy {
    static func accepts(
        generation: UInt64,
        currentGeneration: UInt64,
        sessionId: String?,
        currentSessionId: String?,
        fingerprintUnchanged: Bool,
        isProcessing: Bool,
        isCompacting: Bool,
        isTruncatingForRetry: Bool
    ) -> Bool {
        guard let sessionId, sessionId == currentSessionId else { return false }
        guard generation == currentGeneration else { return false }
        guard fingerprintUnchanged else { return false }
        return !isProcessing && !isCompacting && !isTruncatingForRetry
    }
}

/// Row role as far as the display window planner cares.
enum DisplayHistoryRowKind: Equatable, Sendable {
    case userTurn
    case assistant
    case compactDivider
    case systemInfo
}

/// Pure projection plan over the DISPLAY rows only. The model history
/// (`agentHistory` / `effectiveAgentHistory()`) is never planned or sliced by
/// this type; it always stays complete.
///
/// STATUS: R19.2 bounded the list's RENDER window over a full `vm.messages`.
/// R19.4 P2 additionally makes `vm.messages` itself the bounded window loaded
/// by `loadSession` (from one DB tail page), while the model history stays
/// complete. This legacy in-memory plan is kept for the full-array cases
/// (remote sessions, no pager rows, tests).
struct DisplayHistoryPagePlan: Equatable, Sendable {
    static let defaultPageSize = 60

    /// Total number of display rows (including the compact divider).
    let totalRowCount: Int
    /// Inclusive index of the first loaded row.
    let loadedStart: Int
    /// Number of loaded rows.
    let loadedCount: Int

    /// Exclusive end index of the loaded window.
    var loadedEnd: Int { loadedStart + loadedCount }
    var hasEarlier: Bool { loadedStart > 0 }
    var loadedRange: Range<Int> { loadedStart..<loadedEnd }

    /// Last page of the transcript (what the user lands on).
    static func initial(totalRowCount: Int, pageSize: Int = defaultPageSize) -> DisplayHistoryPagePlan {
        let total = max(0, totalRowCount)
        let size = max(1, pageSize)
        let count = min(total, size)
        return DisplayHistoryPagePlan(totalRowCount: total, loadedStart: total - count, loadedCount: count)
    }

    /// Extends the window upward by one page. The proposed start is moved
    /// back to the beginning of the turn that straddles it so an assistant
    /// reply is never shown without the user turn that opened it.
    func loadingEarlier(rows: [DisplayHistoryRowKind], pageSize: Int = defaultPageSize) -> DisplayHistoryPagePlan {
        guard hasEarlier else { return self }
        let size = max(1, pageSize)
        let proposed = max(0, loadedStart - size)
        let aligned = Self.turnAlignedStart(proposed, rows: rows, limit: loadedStart)
        let newStart = min(aligned, loadedStart)
        let newEnd = loadedEnd
        return DisplayHistoryPagePlan(totalRowCount: totalRowCount, loadedStart: newStart, loadedCount: newEnd - newStart)
    }

    /// Walks back from `proposed` while the row at the candidate boundary is
    /// not the start of a visible turn (user bubble / compact divider /
    /// system info). Assistant rows belong to the turn opened by the closest
    /// preceding user turn, so a page never begins mid-turn. Bounded by
    /// `limit` (the current window start) so the walk always terminates.
    static func turnAlignedStart(_ proposed: Int, rows: [DisplayHistoryRowKind], limit: Int) -> Int {
        let total = rows.count
        guard total > 0 else { return 0 }
        let upper = min(max(0, limit), total - 1)
        // Never propose a boundary later than the current window start.
        var index = min(max(0, proposed), upper)
        while index > 0 && index <= upper {
            switch rows[index] {
            case .userTurn, .compactDivider, .systemInfo:
                return index
            case .assistant:
                index -= 1
            }
        }
        return max(0, index)
    }
}

// MARK: - R19.2 P2: real database keyset paging

/// Stable keyset position of one persisted message row. Uniquely identifies a
/// row in the canonical `(sort_order, created_at, id)` ordering.
///
/// A single-key (`sort_order`) cursor is NOT enough: `sort_order` can repeat
/// between remote-merge races and `deleteMessagesAfter` documents that ties are
/// tolerated by design. The triple matches the canonical ORDER BY used by
/// `loadMessages`, `deleteMessagesAfter` and the repair paths, so a page read
/// and a full read always agree on the row order.
struct DisplayHistoryCursor: Equatable, Sendable, Codable {
    let sortOrder: Int
    let createdAt: Double
    let id: String

    init(sortOrder: Int, createdAt: Double, id: String) {
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.id = id
    }
}

/// What the paging planner needs to know about one DB row WITHOUT its decoded
/// body. `role` is the raw DB string so this file needs no model dependency.
struct DisplayHistoryRowDescriptor: Equatable, Sendable {
    let cursor: DisplayHistoryCursor
    let role: String
    /// `RawMessage.isInternalBridge` equivalent (role-alternation bridge row).
    let isInternalBridge: Bool
    /// `RawMessage.isToolResultOnly || isInternalResultCarrier` equivalent.
    let isInvisibleCarrier: Bool
    /// R19.6 P2: a user-role row whose whole text is the app's own
    /// `<system-reminder>` note. It renders NO bubble (the merge pass skips
    /// it), so it must never be chosen as a visible page/turn boundary just
    /// because its role is "user".
    var isInvisibleReminder: Bool = false
}

/// Pure paging maths for the real DB read. Every decision that could silently
/// drop display history is made here and covered by
/// `R19DisplayHistoryPagePolicyTests`.
enum DisplayHistoryPagePolicy {
    /// Default number of DB rows read for one display page. Sized to cover
    /// several screens of tool-heavy turns; the turn-alignment walk may read
    /// past it when one turn is longer than the page.
    static let defaultPageRowBudget = 90

    /// Hard ceiling on rows read while walking back to a turn boundary so one
    /// page load can never become a full-table read. When hit, the page starts
    /// at the oldest row read; the next page continues above it and alignment
    /// is applied again there.
    static let maxAlignmentLookbackRows = 600

    /// Raw DB role strings that can begin a visible page.
    static let visibleTurnRoles: Set<String> = ["user"]
    /// Roles that are UI-only separators (never persisted as messages today,
    /// but kept for completeness if a row carries them).
    static let separatorRoles: Set<String> = ["compactDivider", "systemInfo"]

    /// True when the row renders a visible turn boundary: a real user message,
    /// a compact divider row, or a system-info row.
    ///
    /// Assistant rows and tool-result carriers belong to the turn opened by the
    /// closest preceding user row, so they are NEVER a valid page start.
    static func isTurnBoundary(_ row: DisplayHistoryRowDescriptor) -> Bool {
        if row.isInternalBridge || row.isInvisibleCarrier || row.isInvisibleReminder { return false }
        return visibleTurnRoles.contains(row.role) || separatorRoles.contains(row.role)
    }

    /// Turn-aligned start index into an ASCENDING descriptor array, used when
    /// the caller already holds the complete array (loadSession's full read
    /// path) and only needs to know where the display window begins.
    ///
    /// The walk never moves FORWARD past `requestedStart`, so the resulting
    /// window is never smaller than asked for.
    static func turnAlignedStartIndex(
        in rows: [DisplayHistoryRowDescriptor],
        requestedStart: Int
    ) -> Int {
        guard !rows.isEmpty else { return 0 }
        var index = min(max(0, requestedStart), rows.count - 1)
        while index > 0 {
            if isTurnBoundary(rows[index]) { return index }
            index -= 1
        }
        return 0
    }

    /// Index of the first row at/after `requestedStart` that is a visible user
    /// turn (never a carrier), or `rows.count` when none exists. Lets a
    /// prepended page end just before the current window's first turn instead
    /// of duplicating a turn.
    static func nextUserTurnIndex(
        in rows: [DisplayHistoryRowDescriptor],
        from requestedStart: Int
    ) -> Int {
        var index = min(max(0, requestedStart), rows.count)
        while index < rows.count {
            if rows[index].role == "user"
                && !rows[index].isInternalBridge
                && !rows[index].isInvisibleCarrier
                && !rows[index].isInvisibleReminder {
                return index
            }
            index += 1
        }
        return rows.count
    }

    /// Number of rows a single page read should request from SQL, growing when
    /// the caller knows the compact divider must be included with its anchor.
    static func readBudget(pageRowBudget: Int, compactBoundaryDistance: Int?) -> Int {
        let base = max(1, pageRowBudget)
        guard let distance = compactBoundaryDistance, distance > 0 else { return base }
        // The divider must be visible with its anchor turn: read one extra page
        // above it when it is reasonably close, never unbounded.
        if distance <= base * 4 { return min(maxAlignmentLookbackRows, distance + base) }
        return base
    }

    /// Merge a newly-read OLDER page in front of the rows already on screen,
    /// dropping any overlap and stopping at the current first user turn so a
    /// turn is never rendered twice.
    ///
    /// Both arrays are ascending. Returns only the rows that should be
    /// PREPENDED (oldest → newest), never the whole merged list.
    static func rowsToPrepend(
        olderPage: [DisplayHistoryRowDescriptor],
        currentWindow: [DisplayHistoryRowDescriptor]
    ) -> [DisplayHistoryRowDescriptor] {
        guard !olderPage.isEmpty else { return [] }
        guard let currentFirstTurn = currentWindow.firstIndex(where: { isTurnBoundary($0) }) else {
            return olderPage
        }
        let currentFirstCursor = currentWindow[currentFirstTurn].cursor
        // Cut the older page at the first row that is already covered by the
        // current window (by cursor identity, not by index guesswork).
        if let overlap = olderPage.firstIndex(where: { $0.cursor == currentFirstCursor }) {
            return Array(olderPage[..<overlap])
        }
        return olderPage
    }

    // MARK: - R19.2 P2: bounded first-screen window over the full display array

    /// One ASCENDING display row as the window reconciler sees it: its DB
    /// position (`sourceSortOrder` — the FIRST raw row that produced this UI
    /// message) and whether it is a visible turn boundary (so a window start can
    /// land on it).
    struct DisplayWindowRow: Equatable, Sendable {
        let sourceSortOrder: Int
        let isTurnBoundary: Bool
        init(sourceSortOrder: Int, isTurnBoundary: Bool) {
            self.sourceSortOrder = sourceSortOrder
            self.isTurnBoundary = isTurnBoundary
        }
    }

    /// Start INDEX of a bounded first-screen window over the display array the
    /// list was given. Before R19.4 that array was the complete `vm.messages`
    /// (always full); with the R19.4 P2 bounded load it is already the loaded
    /// window, and this returns 0 when the window fits `maxRows`. The window
    /// begins at the earliest user turn whose row count still fits `maxRows`
    /// from the tail — i.e. the trailing `maxRows` rows, walked UP to a visible
    /// turn boundary so the first screen never opens on an assistant reply
    /// sliced off its user turn.
    ///
    /// Returns 0 when the whole array fits (short sessions render everything,
    /// identical to the pre-paging behaviour).
    static func boundedFirstScreenStart(
        rows: [DisplayWindowRow],
        maxRows: Int
    ) -> Int {
        guard !rows.isEmpty else { return 0 }
        let budget = max(1, maxRows)
        let naiveStart = max(0, rows.count - budget)
        guard naiveStart > 0 else { return 0 }
        // Walk up to the nearest visible turn boundary at or above naiveStart.
        var index = naiveStart
        while index > 0 {
            if rows[index].isTurnBoundary { return index }
            index -= 1
        }
        return 0
    }

    /// True when the row whose `sourceSortOrder` equals `boundarySortOrder`
    /// belongs to the window that starts at `firstKeptSortOrder`. Used to decide
    /// whether an OLDER DB page genuinely continues above the current window
    /// (no overlap) rather than re-covering a turn already on screen.
    static func olderPageExtendsAbove(
        olderPage: [DisplayHistoryRowDescriptor],
        firstKeptSortOrder: Int
    ) -> Bool {
        guard let last = olderPage.last else { return false }
        // The older page is ascending; its newest row must sit strictly above
        // the current window's first row, otherwise it overlaps and must be cut.
        return last.cursor.sortOrder < firstKeptSortOrder
    }

    /// R19.6 P2: how a bounded read ended. When a single turn is longer than
    /// `maxAlignmentLookbackRows` the page cannot reach a visible turn
    /// boundary without becoming unbounded; it is then cut at the OLDEST row
    /// read, anchored by that row's stable cursor id (never by a window row
    /// count). The next page continues strictly before that cursor.
    struct PageEnd: Equatable, Sendable {
        let startsAtBoundary: Bool
        let reachedSessionStart: Bool
        let hitLookbackCeiling: Bool
        var isMidTurnSlice: Bool { !startsAtBoundary && !reachedSessionStart && hitLookbackCeiling }
    }

    static func pageEnd(
        oldestRowIsBoundary: Bool,
        reachedSessionStart: Bool,
        budget: Int,
        hardLimit: Int = maxAlignmentLookbackRows
    ) -> PageEnd {
        PageEnd(
            startsAtBoundary: oldestRowIsBoundary,
            reachedSessionStart: reachedSessionStart,
            hitLookbackCeiling: !oldestRowIsBoundary && !reachedSessionStart && budget >= hardLimit
        )
    }

    /// R19.6 P2: segment size used when a reader can only return the whole
    /// transcript. Callers read fixed-size keyset slices and concatenate in
    /// memory instead of issuing one unbounded full-table query.
    static let defaultRemoteSegmentRows = 120
    static let maxRemoteSegmentRows = 400
    static func remoteSegmentBudget(_ requested: Int? = nil) -> Int {
        let raw = requested ?? defaultRemoteSegmentRows
        return min(max(1, raw), max(240, maxRemoteSegmentRows))
    }
}

// MARK: - R19.6 P2: interrupted-tail policy

/// Pure predicate behind the "Interrupted" resume banner / paused badge.
/// Fed from the LAST PERSISTED row of a session (paged tail query), never from
/// the bounded UI window or from a partially loaded `agentHistory`.
enum InterruptedTailPolicy {
    // Stop commits the visible text and a separate, hidden final part. Never
    // match a substring in ordinary text (e.g. a quotation of the reminder).
    static let stoppedTextMarker = "<system-reminder>The user stopped this response. Content may be incomplete.</system-reminder>"

    static func isStoppedText<Part>(_ parts: [Part], text: (Part) -> String?) -> Bool {
        guard parts.count > 1, let last = parts.last, text(last) == stoppedTextMarker else { return false }
        return parts.dropLast().allSatisfy { part in
            guard let value = text(part) else { return false }
            return !value.isEmpty && value != stoppedTextMarker
        }
    }

    static func isInterrupted(role: String,
                              allToolResults: Bool,
                              isContinueMessage: Bool,
                              hasToolUse: Bool) -> Bool {
        if role == MessageRoleName.user {
            // Stopped mid-tool round, an explicit continue nudge, or an
            // unanswered user turn left without any assistant row.
            return allToolResults || isContinueMessage || (!allToolResults && !isContinueMessage)
        }
        if role == MessageRoleName.assistant { return hasToolUse }
        return false
    }

    enum MessageRoleName {
        static let user = "user"
        static let assistant = "assistant"
    }
}
