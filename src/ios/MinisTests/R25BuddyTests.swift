import XCTest
@testable import Minis

final class R25BuddyTests: XCTestCase {
    private func fixture(_ region: R25Region, key: Bool = true) -> R25Account {
        R25Account(region: region, uid: "test-user", label: "Fixture", accessToken: "fixture-value-not-a-key",
                   refreshToken: nil, expiresAt: nil, isAPIKey: key)
    }

    func testIsolation() throws {
        let cn = fixture(.cn), global = fixture(.global)
        XCTAssertNotEqual(R25Buddy.instanceID(cn), R25Buddy.instanceID(global))
        XCTAssertEqual(R25Buddy.accountID(R25Buddy.instanceID(global)), global.id)
        XCTAssertNil(R25Buddy.accountID("ordinary"))
        XCTAssertNil(R25Buddy.accountID("r25-workbuddy-"))
        let request = try R25Buddy.authorized(cn, path: "/v2/chat/completions")
        XCTAssertEqual(request.url?.host, "copilot.tencent.com")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertThrowsError(try R25Buddy.authorized(cn, path: "https://example.org/"))
        XCTAssertThrowsError(try R25Buddy.authorized(global, path: "//copilot.tencent.com/path"))
        var oauth = fixture(.global, key: false)
        oauth.transferDomain = "workbuddy.cn"
        XCTAssertThrowsError(try R25Buddy.authorized(oauth, path: "/v3/config"))
        oauth.transferDomain = "workbuddy.ai"
        oauth.expiresAt = .distantPast
        XCTAssertThrowsError(try R25Buddy.authorized(oauth, path: "/v3/config"))
    }

    func testModelCapabilities() {
        let row: [String: Any] = ["id": "m", "maxInputTokens": 320000, "supportsImages": true,
                                  "reasoning": ["supportedEfforts": ["high"]]]
        let models = R25Buddy.parseModels(["agents": [["name": "cli", "models": ["m"]]],
                                          "models": [row, row, ["id": "other"]]])
        XCTAssertEqual(models.map { $0.id }, ["m"])
        XCTAssertEqual(models.first?.contextWindow, 320000)
        XCTAssertEqual(models.first?.reasoningEffortValues, ["high"])
        XCTAssertTrue(models.first?.modalityOverride?.contains(.imageInput) == true)
    }

    func testReportedLimitsNeverTreatStatusOrRequestedCountAsCapacity() {
        func parse(_ text: String) -> R25LimitHint? {
            R25LimitHint.parse(text, entryID: "e", sessionID: "s")
        }
        XCTAssertNil(parse("503 Service Unavailable"))
        XCTAssertNil(parse("429 requests remaining 0, max_turns: 100"))
        XCTAssertNil(parse("context_length_exceeded: requested 420000 tokens"))
        XCTAssertEqual(parse("maximum context length is 320,000 tokens, requested 420000 tokens")?.tokens, 320000)
        XCTAssertEqual(parse("session_turn_limit_exceeded: max_user_turns: 100")?.turns, 100)
        XCTAssertNil(parse("session_turn_limit_exceeded: max_model_turns: 20"))
    }

    func testChatKeepsToolPairs() throws {
        let payload: [String: Any] = ["model": "test", "max_completion_tokens": 256, "messages": [
            ["role": "developer", "content": "instruction"],
            ["role": "assistant", "tool_calls": [["id": "call-1"]]],
            ["role": "tool", "tool_call_id": "call-1", "content": "done"]
        ] as [[String: Any]]]
        let bytes = try R25Buddy.chatPayload(JSONSerialization.data(withJSONObject: payload))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["max_tokens"] as? Int, 256)
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.last?["tool_call_id"] as? String, "call-1")
    }

    func testStreamErrorDoesNotBecomeAnEmptySuccess() {
        XCTAssertThrowsError(try R25Buddy.validateEvent(["error": ["message": "private-fixture"]])) { error in
            XCTAssertFalse(error.localizedDescription.contains("private-fixture"))
        }
        XCTAssertThrowsError(try R25Buddy.validateEvent(["type": "response.failed"]))
        XCTAssertNoThrow(try R25Buddy.validateEvent(["error": NSNull()]))
    }

    func testUnknownIsNotFree() {
        XCTAssertNil(R25Buddy.remaining([:]))
        XCTAssertNil(R25Buddy.remaining(["Packages": [["CycleTotalCapacity": 16]]]))
        XCTAssertEqual(R25Buddy.remaining(["CreditGroups": [["CycleTotalCapacity": "17", "CycleUsedCapacity": "4"]],
                                           "Packages": [["CycleRemainCapacity": 13]]]), "13")
    }
}
