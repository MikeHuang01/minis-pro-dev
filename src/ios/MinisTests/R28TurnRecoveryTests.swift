import XCTest
@testable import Minis

final class R28TurnRecoveryTests: XCTestCase {
    func testManyShortMessagesStillReduceHistoryButDefaultDoesNot() {
        typealias P = R25ContinuityPolicy
        XCTAssertTrue(P.worthSummarizing(tokenGain: -400, budget: .init(userRoundLimit: 100), rounds: 90))
        XCTAssertFalse(P.worthSummarizing(tokenGain: -400, budget: .init(userRoundLimit: 100), rounds: 89))
        XCTAssertFalse(P.worthSummarizing(tokenGain: 0, budget: .init(), rounds: 100))
        XCTAssertFalse(P.worthSummarizing(tokenGain: 0, budget: .init(userRoundLimit: 2), rounds: 2))
    }

    func testOnlyExplicitInputHistoryRejections() {
        func accepts(_ reason: String) -> Bool {
            R28TurnRecovery.isHistoryRejection(LLMError.providerError(message: reason))
        }
        XCTAssertTrue(accepts("too_many_messages"))
        for reason in ["429 too_many_messages", "503 too_many_messages", "quota exceeded",
                       "session_turn_limit_exceeded: max_model_turns: 100", "session_turn_limit_exceeded: max_user_turns: 100",
                       "new session required: too_many_messages", "请切换会话", "invalid API key", "empty stream"] {
            XCTAssertFalse(accepts(reason))
        }
        XCTAssertFalse(R28TurnRecovery.isHistoryRejection(LLMError.rateLimited))
        XCTAssertFalse(R28TurnRecovery.isHistoryRejection(LLMError.cancelled))
    }

    func testCapacityIsNotTurnEvidenceAndSessionRefusalsAreNotReplayable() {
        let refusal = "session_turn_limit_exceeded: max_user_turns: 100"
        XCTAssertTrue(R28TurnRecovery.isUpstreamSessionRefusal(LLMError.providerError(message: refusal)))
        XCTAssertFalse(R28TurnRecovery.canOfferLimitHint(LLMError.transientError(message: refusal, statusCode: 503)))
        XCTAssertFalse(R28TurnRecovery.canOfferLimitHint(LLMError.providerError(message: "HTTP 503 " + refusal)))
        XCTAssertFalse(R28TurnRecovery.isUpstreamSessionRefusal(LLMError.providerError(message: "503 " + refusal)))
    }

    @MainActor func testCheckpointKeepsWholeTailAndNeedsSummary() {
        var history: [AgentMessage] = []
        for i in 0..<5 {
            history.append(AgentMessage(role: .user, parts: [.text("question " + String(i))], dbMessageId: "u" + String(i)))
            if i < 4 {
                history.append(AgentMessage(role: .assistant, parts: [.text("answer " + String(i))], dbMessageId: "a" + String(i)))
            }
        }
        let start = history[2].anchorId
        XCTAssertEqual(R29continuity41Dispatch.checkpoint(in: history, freshUser: history[8].anchorId, limit: 4), start)
        XCTAssertNil(R29continuity41Dispatch.retainingTail(in: history, from: start, summary: ""))
        let tail = R29continuity41Dispatch.retainingTail(in: history, from: start, summary: "Prior question and answer")
        XCTAssertEqual(tail?.map { $0.anchorId }, history.dropFirst(2).map { $0.anchorId })
        XCTAssertEqual(history[2].parts.count, 1)
        XCTAssertEqual(tail?.first?.parts.count, 2)
        history.insert(AgentMessage(role: .user, parts: [.toolResult(id: "orphan", name: "t", content: "", isError: false)]), at: 3)
        XCTAssertNil(R29continuity41Dispatch.retainingTail(in: history, from: start, summary: "Valid summary"))
    }

    func testNeverReplayToolLoopsOrResumedAttempts() {
        for flags in 0..<64 {
            let result = R28TurnRecovery.canRecover(attempts: flags & 1 == 0 ? 1 : 2, turn: flags & 2,
                isResume: flags & 4 != 0, grouped: flags & 8 != 0, alreadyCompacted: flags & 16 != 0,
                hasPendingWork: flags & 32 != 0)
            XCTAssertEqual(result, flags == 0)
        }
    }
}
