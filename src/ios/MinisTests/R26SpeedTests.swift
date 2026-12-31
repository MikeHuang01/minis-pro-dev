import Foundation
import XCTest
@testable import Minis

final class R26SpeedTests: XCTestCase {
    func testFirstVisibleTextAndDeliveryWindowIgnoreNonTextAndTrailingEvents() throws {
        var sample = QuickTestTextSample()
        sample.receive(.started, at: 0.04)
        sample.receive(.usage(LLMUsage(inputTokens: 99, outputTokens: 42,
                                      cacheCreationInputTokens: nil, cacheReadInputTokens: nil)), at: 0.08)
        sample.receive(.text(""), at: 0.10)
        sample.receive(.text("  \t"), at: 0.20)
        sample.receive(.text("你"), at: 0.50)
        sample.receive(.text("好👩‍💻"), at: 0.75)
        sample.receive(.text("\n"), at: 1.00)
        sample.receive(.finished(stopReason: "stop"), at: 1.25)

        let result = sample.metrics(total: 1.50)
        XCTAssertEqual(sample.text.trimmingCharacters(in: .whitespacesAndNewlines), "你好👩‍💻")
        XCTAssertEqual(result.firstText, 0.50)
        XCTAssertEqual(result.total, 1.50)
        XCTAssertEqual(try XCTUnwrap(result.charactersPerSecond), 8, accuracy: 0.01)
    }

    func testWhitespaceAndBufferedStreamsDoNotInventSpeed() {
        var sample = QuickTestTextSample()
        sample.receive(.text(" \n"), at: 0.5)
        XCTAssertNil(sample.metrics(total: 1).firstText)
        XCTAssertNil(sample.metrics(total: 1).charactersPerSecond)
        sample.receive(.text("hello"), at: 1.0)
        XCTAssertEqual(sample.metrics(total: 1.5).firstText, 1.0)
        XCTAssertNil(sample.metrics(total: 1.5).charactersPerSecond)
        sample.receive(.text(" world"), at: 1.01)
        XCTAssertNil(sample.metrics(total: 1.5).charactersPerSecond)
    }

    func testCombiningScalarAcrossDeltasDoesNotInflateSpeed() {
        var sample = QuickTestTextSample()
        sample.receive(.text("e"), at: 0.5)
        sample.receive(.text("\u{301}"), at: 1.0)
        XCTAssertEqual(sample.text.count, 1)
        XCTAssertNil(sample.metrics(total: 1.1).charactersPerSecond)
    }

    func testSplitThinkingPrefixDoesNotSetFirstVisibleTextOrInflateSpeed() throws {
        var sample = QuickTestTextSample()
        sample.receive(.text("<thi"), at: 0.30)
        sample.receive(.text("nk>Some hidden text</thi"), at: 0.60)
        XCTAssertNil(sample.metrics(total: 0.70).firstText)
        sample.receive(.text("nk>Hello"), at: 0.75)
        sample.receive(.text("!"), at: 1.00)
        sample.finish()
        let result = sample.metrics(total: 1.50)
        XCTAssertEqual(sample.text, "Hello!")
        XCTAssertEqual(result.firstText, 0.75)
        XCTAssertEqual(try XCTUnwrap(result.charactersPerSecond), 4, accuracy: 0.01)
    }

    @MainActor
    func testTextFirstAutostartsOnceAndLeavesAllMediaManual() async throws {
        let all: ModelModality = [.textOutput, .imageOutput, .audioInput, .audioOutput]
        var invoked: [ModelQuickTestSheet.Kind] = []
        let session = TestSession(entry: entry(all)) { kind, _ in
            invoked.append(kind)
            return (.text("ok"), QuickTestMetrics(total: 1))
        }
        XCTAssertEqual(session.runs.map(\.kind), [.text, .imageGen, .speechOut, .transcription])
        let initial = try XCTUnwrap(session.runInitialIfNeeded())
        XCTAssertNil(session.runInitialIfNeeded())
        XCTAssertNil(session.run(.imageGen))
        await initial.value
        XCTAssertEqual(invoked, [.text])
        XCTAssertTrue(session.runs.dropFirst().allSatisfy { $0.state == .idle && $0.metrics == nil })
        let manual = try XCTUnwrap(session.run(.imageGen))
        await manual.value
        XCTAssertEqual(invoked, [.text, .imageGen])
    }

    @MainActor
    func testMediaOnlyDoesNotAutostart() {
        let session = TestSession(entry: entry([.audioOutput, .audioInput])) { _, _ in
            XCTFail("Opening the sheet must not spend a media request")
            return (.audio(Data()), QuickTestMetrics(total: 1))
        }
        XCTAssertNil(session.runInitialIfNeeded())
        XCTAssertEqual(session.runs.map(\.kind), [.speechOut, .transcription])
        XCTAssertFalse(session.isRunning)
    }

    @MainActor
    func testCancelKeepsSingleFlightUntilExitAndDropsLateSuccess() async throws {
        let gate = R26TestRunGate()
        var calls = 0
        let session = TestSession(entry: entry([.textOutput, .imageOutput])) { _, _ in
            calls += 1
            if calls == 1 { await gate.suspend() }
            return (.text("response"), QuickTestMetrics(total: 1, firstText: 0.25))
        }
        let first = try XCTUnwrap(session.run(.text))
        await gate.waitUntilSuspended()
        session.cancel()
        XCTAssertTrue(session.isRunning)
        XCTAssertNil(session.run(.text))
        XCTAssertNil(session.run(.imageGen))
        gate.release()
        await first.value
        XCTAssertFalse(session.isRunning)
        XCTAssertEqual(session.runs[0].state, .cancelled)
        XCTAssertNil(session.runs[0].metrics)
        let retry = try XCTUnwrap(session.run(.text))
        await retry.value
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(session.runs[0].state, .text("response"))
        XCTAssertEqual(session.runs[0].metrics?.firstText, 0.25)
    }

    @MainActor
    func testRawProviderErrorsAreNotShownInTestResults() async throws {
        let session = TestSession(entry: entry(.textOutput)) { _, _ in throw SampleError() }
        let run = try XCTUnwrap(session.run(.text))
        await run.value
        guard case .failure(let message) = session.runs[0].state else {
            return XCTFail("A failed request must display the safe error state")
        }
        XCTAssertFalse(message.contains("private.example"))
        XCTAssertFalse(message.contains("test-token"))
        XCTAssertNotNil(session.runs[0].metrics?.total)
        XCTAssertNil(session.runs[0].metrics?.firstText)
    }

    private func entry(_ modalities: ModelModality) -> ModelEntry {
        ModelEntry(providerInstanceId: "speed-test", model: LLMModel(
            id: "speed-test", displayName: "Test", provider: "OpenAI", modalityOverride: modalities))
    }

    private struct SampleError: LocalizedError {
        var errorDescription: String? { "https://private.example returned test-token" }
    }
}

@MainActor
private final class R26TestRunGate {
    private var suspended: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation { continuation in
            suspended = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilSuspended() async {
        if suspended != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}
