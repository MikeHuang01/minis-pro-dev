import XCTest
@testable import Minis

final class R28SubscriptionStreamTests: XCTestCase {
    func testRefusalUsesOnlyRecognizedStructuredFields() throws {
        let nested = Data(#"{"error":{"code":"context_length_exceeded","message":"sensitive"}}"#.utf8)
        let reason = try XCTUnwrap(R32Refusal.classify(nested))
        XCTAssertEqual(reason, .context)
        XCTAssertFalse(R25Buddy.userMessage(R25Buddy.Failure.requestRefusal(reason)).contains("sensitive"))
        XCTAssertEqual(R32Refusal.classify(Data(#"{"error":{"param":"tools[0].function"}}"#.utf8)), .tools)
        XCTAssertEqual(R32Refusal.classify(Data(#"{"Response":{"Error":{"Code":"Model_Not_Found"}}}"#.utf8)), .model)
        XCTAssertNil(R32Refusal.classify(Data(#"{"message":"model_access_denied"}"#.utf8)))
        XCTAssertNil(R32Refusal.classify(Data(repeating: 65, count: 8193)))
        XCTAssertNil(R32Refusal.classify(Data("<html>error</html>".utf8)))
        XCTAssertEqual(R25Buddy.streamFailure(401), .unauthorized)
        XCTAssertEqual(R25Buddy.streamFailure(400), .badRequest(400))
    }

    func testVisibleContentDoesNotLeakReasoningOrNonText() {
        XCTAssertEqual(R25Buddy.visibleText("OK"), "OK")
        let parts: [[String: Any]] = [["type": "reasoning", "text": "hidden"],
                                       ["type": "text", "text": "O"],
                                       ["type": "output_text", "text": ["value": "K"]]]
        XCTAssertEqual(R25Buddy.visibleText(parts), "OK")
        XCTAssertNil(R25Buddy.visibleText(NSNull()))
    }

    func testToolOnlyReplyIsNotAnEmptyCompletion() {
        XCTAssertNil(R25Buddy.outputFailure(hasText: false, hasTools: true, hasReasoning: true, finishReason: "tool_calls"))
        XCTAssertNil(R25Buddy.outputFailure(hasText: true, hasReasoning: true, finishReason: "stop"))
        XCTAssertEqual(R25Buddy.outputFailure(hasText: false, hasReasoning: true, finishReason: "length"), .outputLimit)
        XCTAssertEqual(R25Buddy.outputFailure(hasText: false, hasReasoning: true, finishReason: "stop"), .reasoningOnly)
        XCTAssertEqual(R25Buddy.outputFailure(hasText: false, hasReasoning: false, finishReason: nil), .emptyReply)
    }

    func testStreamStatusAndBusinessFailureAreSanitized() {
        XCTAssertEqual(R25Buddy.streamFailure(307), .redirect)
        XCTAssertEqual(R25Buddy.streamFailure(429), .rateLimited)
        XCTAssertNil(R25Buddy.streamFailure(200))
        XCTAssertThrowsError(try R25Buddy.validateEvent(["success": false, "message": "not-for-display"])) { error in
            XCTAssertFalse(error.localizedDescription.contains("not-for-display"))
        }
        XCTAssertThrowsError(try R25Buddy.validateEvent(["error": ["code": "rate_limit_exceeded"]])) { error in
            XCTAssertEqual(error as? R25Buddy.Failure, .rateLimited)
        }
    }
}
