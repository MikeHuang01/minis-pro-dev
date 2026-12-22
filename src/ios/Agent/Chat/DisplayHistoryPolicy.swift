import Foundation

// R18 P2 (Foundation-only, compiled into the app and the standalone harness):
// pure policies for committing a prepared display history and for a future
// row window. Nothing here touches ChatMessage / UIKit / the database.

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
/// STATUS (R18.1 P2): groundwork only. `loadSession` still commits the full
/// display array to `messages`; no list UI consumes this plan yet, so paging
/// is NOT active. It exists so the turn-aligned window maths can be reviewed
/// and executed independently before any UI wiring.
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
