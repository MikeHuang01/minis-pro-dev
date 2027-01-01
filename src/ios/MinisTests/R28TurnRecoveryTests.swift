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
        XCTAssertTrue(accepts("session_turn_limit_exceeded: max_user_turns: 100"))
        XCTAssertTrue(accepts("too_many_messages"))
        for reason in ["429 too_many_messages", "503", "quota exceeded", "session_turn_limit_exceeded: max_model_turns: 100",
                       "new session required: too_many_messages", "请切换会话", "invalid API key", "empty stream"] {
            XCTAssertFalse(accepts(reason))
        }
        XCTAssertFalse(R28TurnRecovery.isHistoryRejection(LLMError.rateLimited))
        XCTAssertFalse(R28TurnRecovery.isHistoryRejection(LLMError.cancelled))
    }

    func testFreshCheckpointExcludesResumeAndGroupedFallback() {
        XCTAssertTrue(R28TurnRecovery.isFreshNormalSession(attempts: 1, turn: 0, isResume: false, grouped: false))
        XCTAssertFalse(R28TurnRecovery.isFreshNormalSession(attempts: 2, turn: 0, isResume: false, grouped: false))
        XCTAssertFalse(R28TurnRecovery.isFreshNormalSession(attempts: 1, turn: 0, isResume: true, grouped: false))
        XCTAssertFalse(R28TurnRecovery.isFreshNormalSession(attempts: 1, turn: 0, isResume: false, grouped: true))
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