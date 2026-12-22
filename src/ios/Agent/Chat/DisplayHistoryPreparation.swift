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
}
