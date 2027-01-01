import Foundation

/// Only a refused, unopened request is eligible. A capacity/identity error,
/// an interrupted stream or a tool continuation must never replay a turn.
enum R28TurnRecovery {
    static func isHistoryRejection(_ error: Error) -> Bool {
        guard let failure = error as? LLMError, case .providerError(let reason) = failure else { return false }
        let s = String(reason.prefix(4096)).lowercased()
        guard !["429", "503", "rate_limit", "quota", "限流", "配额", "余额", "daily", "per minute",
                "max_model_turns", "new session required", "新建会话", "切换会话"].contains(where: { s.contains($0) }) else { return false }
        return s.contains("too_many_messages") || s.contains("max_user_turns_exceeded") ||
            (s.contains("session_turn_limit_exceeded") && (s.contains("max_user_turns") || s.contains("user_turn_limit"))) ||
            s.contains("maximum number of messages") || s.contains("对话消息数量超过上限")
    }

    static func canRecover(attempts: Int, turn: Int, isResume: Bool, grouped: Bool,
                           alreadyCompacted: Bool, hasPendingWork: Bool) -> Bool {
        attempts == 1 && turn == 0 && !isResume && !grouped && !alreadyCompacted && !hasPendingWork
    }
}

extension AIChatViewModel {
    @MainActor func r28ReduceRejectedHistory(entryID: String, bubble: UUID, sentCount: Int) async -> Bool {
        guard let sid = sessionId, !Task.isCancelled, !turnWasStopped, !isCompacting,
              r20CanUseGenericTools, !r20WillUsePrivateStorage, !isHelper, sessionSource != "shortcut",
              remoteDeviceId == nil, let current = resolveCurrentEntry(), current.id == entryID,
              let rule = R25ContinuityPolicy.effective(sessionID: sid, entryID: entryID, providerID: current.providerInstanceId),
              rule.scope == .model(entryID: entryID), rule.budget.userRoundLimit != nil,
              let user = agentHistory.last, Self.isRealUserText(user), user.dbMessageId != nil,
              !user.parts.contains(where: { if case .toolResult = $0 { return true }; return false }),
              let previous = agentHistory.dropLast().last, previous.role == .assistant, !previous.isInterrupted,
              let anchor = previous.dbMessageId, previous.parts.allSatisfy({ if case .toolUse = $0 { return false }; return true }),
              let last = messages.last, last.id == bubble, last.blocks.isEmpty, last.content.isEmpty,
              let userIndex = messages.lastIndex(where: { $0.historyAnchorId == user.anchorId }),
              let boundary = messages[..<userIndex].last(where: { $0.role == .assistant && !$0.isCompactedHistory }),
              R25ContinuityPolicy.realUserRoundsAfterMarker(agentHistory, marker: cachedLatestMarker, limit: 6) >= 6
        else { return false }

        let oldMarker = cachedLatestMarker?.id
        await compactBefore(boundary.id, allowDuringProcessing: true, continuityEntryID: entryID,
                            retainedTurn: (anchor, user.anchorId))
        guard !Task.isCancelled, !turnWasStopped, sessionId == sid, r20CanUseGenericTools,
              cachedLatestMarker?.id != oldMarker, cachedLatestMarker?.lastCompactedMessageId == anchor,
              resolveCurrentEntry()?.id == entryID, agentHistory.last?.anchorId == user.anchorId,
              promptQueue.isEmpty, pendingR20ToolBatch == nil, messages.last?.id == bubble else { return false }
        let next = effectiveAgentHistory()
        return next.count < sentCount && next.last?.anchorId == user.anchorId
    }
}
