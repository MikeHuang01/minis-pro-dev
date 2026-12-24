import Foundation

// R18 P2: off-main preparation of BOTH transcript representations from the
// full RawMessage array loaded by ChatStore.
//
//   * model side  — `toAgentMessage` for EVERY row (bridge rows, tool-result
//                   carriers and reasoning included). Never trimmed, never
//                   windowed: `agentHistory` stays the complete transcript and
//                   `effectiveAgentHistory()` keeps applying its existing
//                   compaction/trim rules on top of it.
//   * display side — a pure `ChatMessageDraft` per non-bridge row. Only the
//                   cheap `materialize()` step runs on the main actor.
//
// The input array is the complete session; no LIMIT is applied here or in
// ChatStore. SQLite row decoding stays inside the ChatStore actor.

/// Immutable result of one off-main preparation.
struct PreparedDisplayHistory: @unchecked Sendable {
    /// Full model history, index-aligned with the input `rawMessages`.
    let agentMessages: [AgentMessage]
    /// Display drafts, index-aligned with the input `rawMessages`.
    /// `nil` marks an internal role-alternation bridge row (no UI row).
    let displayDrafts: [ChatMessageDraft?]
}

/// R19.4 P2: immutable result of the MODEL-ONLY preparation of the complete
/// raw array (`prepareModelHistory`). Same rows, same conversion and same
/// `dbMessageId` stamping as `PreparedDisplayHistory.agentMessages`; the
/// full-session display drafts are simply not built alongside it, because the
/// first screen was already rendered from a bounded tail page.
struct PreparedModelHistory: @unchecked Sendable {
    /// Full model history, index-aligned with the input `rawMessages`.
    let agentMessages: [AgentMessage]
}

enum DisplayHistoryPreparer {
    /// Pure, synchronous preparation. Safe to call from any thread/actor; all
    /// inputs are value types and the media resolver is derived from a URL.
    static func prepare(rawMessages: [RawMessage], showThinking: Bool, mediaBaseURL: URL) -> PreparedDisplayHistory {
        let resolver: (MediaRef) -> URL = { ref in
            mediaBaseURL.appendingPathComponent(ref.relativePath)
        }
        var history: [AgentMessage] = []
        history.reserveCapacity(rawMessages.count)
        var drafts: [ChatMessageDraft?] = []
        drafts.reserveCapacity(rawMessages.count)
        for raw in rawMessages {
            // Model history: every row, unchanged semantics. Phase B stamping
            // of the DB row id moves here with it.
            var agentMsg = raw.toAgentMessage(mediaResolver: resolver)
            agentMsg.dbMessageId = raw.id
            history.append(agentMsg)

            // Display history: the same skip loadSession used before building
            // a UI row for the bridge.
            if raw.isInternalBridge {
                drafts.append(nil)
            } else {
                drafts.append(raw.toDisplayDraft(mediaResolver: resolver, showThinking: showThinking))
            }
        }
        return PreparedDisplayHistory(agentMessages: history, displayDrafts: drafts)
    }

    /// Runs `prepare` on a detached, user-initiated task so the main actor is
    /// free to render/serve input while the conversion is in flight. The
    /// caller MUST validate the result with `DisplayHistoryCommitPolicy`
    /// before committing it.
    static func prepareOffMain(rawMessages: [RawMessage], showThinking: Bool, mediaBaseURL: URL) async -> PreparedDisplayHistory {
        await Task.detached(priority: .userInitiated) {
            prepare(rawMessages: rawMessages, showThinking: showThinking, mediaBaseURL: mediaBaseURL)
        }.value
    }

    // MARK: - R19.4 P2: split preparation for the two-phase session load

    /// Model half of preparing the COMPLETE raw array: every row becomes one
    /// `AgentMessage` (bridge rows, tool-result carriers and reasoning
    /// included) with its `dbMessageId` stamped, exactly like `prepare`.
    ///
    /// Nothing is windowed or dropped here; the only difference from `prepare`
    /// is that the display drafts of the whole session are not built on this
    /// pass — the first screen already has the drafts for its bounded page.
    static func prepareModelHistory(rawMessages: [RawMessage], mediaBaseURL: URL) -> PreparedModelHistory {
        let resolver: (MediaRef) -> URL = { ref in
            mediaBaseURL.appendingPathComponent(ref.relativePath)
        }
        var history: [AgentMessage] = []
        history.reserveCapacity(rawMessages.count)
        for raw in rawMessages {
            var agentMsg = raw.toAgentMessage(mediaResolver: resolver)
            agentMsg.dbMessageId = raw.id
            history.append(agentMsg)
        }
        return PreparedModelHistory(agentMessages: history)
    }

    /// Runs `prepareModelHistory` on a detached, utility-priority task. The
    /// first screen is already on screen at this point, so Phase B must not
    /// compete with user input at `.userInitiated`. The caller validates the
    /// result with `DisplayHistoryCommitPolicy` before committing it.
    static func prepareModelHistoryOffMain(rawMessages: [RawMessage], mediaBaseURL: URL) async -> PreparedModelHistory {
        await Task.detached(priority: .utility) {
            prepareModelHistory(rawMessages: rawMessages, mediaBaseURL: mediaBaseURL)
        }.value
    }

    /// Display half of preparing ONE bounded raw page: a pure
    /// `ChatMessageDraft` per non-bridge row, index-aligned with the input.
    /// Used by the bounded first-screen read, so its cost scales with the page
    /// (and never with the session).
    static func prepareDisplayDrafts(rawMessages: [RawMessage], showThinking: Bool, mediaBaseURL: URL) -> [ChatMessageDraft?] {
        let resolver: (MediaRef) -> URL = { ref in
            mediaBaseURL.appendingPathComponent(ref.relativePath)
        }
        var drafts: [ChatMessageDraft?] = []
        drafts.reserveCapacity(rawMessages.count)
        for raw in rawMessages {
            if raw.isInternalBridge {
                drafts.append(nil)
            } else {
                drafts.append(raw.toDisplayDraft(mediaResolver: resolver, showThinking: showThinking))
            }
        }
        return drafts
    }

    /// Runs `prepareDisplayDrafts` on a detached, user-initiated task for the
    /// bounded first-screen page (this is on the path to the first paint).
    static func prepareDisplayDraftsOffMain(rawMessages: [RawMessage], showThinking: Bool, mediaBaseURL: URL) async -> [ChatMessageDraft?] {
        await Task.detached(priority: .userInitiated) {
            prepareDisplayDrafts(rawMessages: rawMessages, showThinking: showThinking, mediaBaseURL: mediaBaseURL)
        }.value
    }
}
