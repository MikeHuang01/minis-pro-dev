import XCTest
import Foundation
@testable import Minis

/// R20 display integration contracts. Uses the real production policies and
/// @MainActor VM entry points; no network, provider, SQLite, or device timing.
@MainActor
final class R20DisplayTests: XCTestCase {
    func testContinuationWaitAfterCompletedToolsKeepsHistoryAndYieldsToContent() {
        let tool = AssistantBlock(kind: .fileReadTool(path: "/fixture"), content: "read_file", toolStatus: .success)
        let text = AssistantBlock(kind: .text, content: "Existing answer")
        let row = ChatMessage(role: .assistant, content: "", blocks: [tool])
        row.isAwaitingModelResponse = true
        XCTAssertTrue(row.shouldShowTypingIndicator)
        tool.toolStatus = .running
        XCTAssertFalse(row.shouldShowTypingIndicator)
        tool.toolStatus = .success
        row.blocks.append(text)
        XCTAssertTrue(row.shouldShowTypingIndicator)
        row.isAwaitingModelResponse = false
        XCTAssertFalse(row.shouldShowTypingIndicator)
        XCTAssertEqual(row.blocks.map(\.id), [tool.id, text.id])
    }

    private func makeVM() -> AIChatViewModel {
        // Tests run in the app-host process. No session is loaded and no send
        // is issued; only in-memory models/tokens are exercised.
        AIChatViewModel()
    }

    private func makeBlock(_ text: String) -> (AIChatViewModel, ChatMessage, AssistantBlock, DisplayRunToken) {
        let vm = makeVM()
        let sid = "r20-display-xctest-" + UUID().uuidString
        vm.sessionId = sid
        // XCTest's host process may not make a synthetic session on-screen.
        // The production active-session gate is bypassed only for this test VM.
        ViewModelCache.shared.setOnScreen(sid, true)
        let block = AssistantBlock(kind: .text, content: "")
        let message = ChatMessage(role: .assistant, content: "", blocks: [block])
        vm.messages = [message]
        let run = vm.beginStreamingDisplayRun(sessionHandle: SessionHandle(id: sid, generation: 1))
        return (vm, message, block, run)
    }

    override func setUp() {
        super.setUp()
        StreamingDisplayTestHooks.activeOverride = true
    }

    override func tearDown() {
        StreamingDisplayTestHooks.activeOverride = nil
        super.tearDown()
    }

    func testRunTokenChangesOnBeginAndReset() {
        let vm = makeVM()
        vm.sessionId = "r20-display-run-" + UUID().uuidString
        let first = vm.beginStreamingDisplayRun()
        let second = vm.beginStreamingDisplayRun()
        XCTAssertNotEqual(first.runGeneration, second.runGeneration)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(vm.currentDisplayRunToken, second)
        let reset = vm.resetStreamingDisplayState(reason: "xctest-stop")
        XCTAssertNotEqual(reset.runGeneration, second.runGeneration)
        XCTAssertEqual(vm.streamingDisplayCoordinator.inFlightCount, 0)
        XCTAssertEqual(vm.streamingDisplayCoordinator.deferredCount, 0)
    }

    func testOldRunCannotWriteNewSamePositionBlock() {
        let (vm, message, block, oldRun) = makeBlock("")
        let oldToken = DisplayBlockToken(run: oldRun, messageId: message.id, blockId: block.id)
        let stale = vm.submitStreamingTextBlockContent(
            runToken: oldRun, messageId: message.id, blockId: block.id,
            text: "旧回答不能落地", cacheAttributedString: false, requestScroll: true
        )
        XCTAssertTrue(stale)
        vm.resetStreamingDisplayState(reason: "regenerate")
        let newBlock = AssistantBlock(kind: .text, content: "")
        let replaced = ChatMessage(role: .assistant, content: "", blocks: [newBlock])
        vm.messages = [replaced]
        let newRun = vm.beginStreamingDisplayRun()
        XCTAssertTrue(vm.commitStreamingDisplayFinal(
            runToken: newRun, messageId: replaced.id, blockId: newBlock.id,
            text: "新回答B", parsedMarkdown: nil, cacheAttributedString: true, requestScroll: false
        ))
        // The old asynchronous completion arrives after B owns the position.
        XCTAssertFalse(vm.setStreamingTextBlockContent(
            runToken: oldRun, messageId: message.id, blockId: block.id,
            text: "旧回答迟到", parsedMarkdown: nil, cacheAttributedString: true, requestScroll: true
        ))
        XCTAssertEqual(newBlock.content, "新回答B")
        XCTAssertFalse(vm.isDisplayTokenCurrent(oldRun))
        XCTAssertTrue(vm.isDisplayTokenCurrent(newRun))
        XCTAssertNil(vm.messages[0].blocks.first(where: { $0.id == oldToken.blockId }))
        XCTAssertFalse(vm.containsDisplayTextBlock(oldToken))
    }

    func testMessageInsertedBeforeTargetDoesNotRedirectFinalWrite() {
        let (vm, message, block, run) = makeBlock("")
        _ = vm.submitStreamingTextBlockContent(
            runToken: run, messageId: message.id, blockId: block.id,
            text: "首段", cacheAttributedString: false, requestScroll: false
        )
        let other = AssistantBlock(kind: .text, content: "别的消息原文")
        let otherMessage = ChatMessage(role: .assistant, content: "别的消息原文", blocks: [other])
        vm.messages.insert(otherMessage, at: 0)
        let final = "首段🙂\n```swift\nlet n = 1\n```\n结束"
        XCTAssertTrue(vm.commitStreamingDisplayFinal(
            runToken: run, messageId: message.id, blockId: block.id,
            text: final, parsedMarkdown: nil, cacheAttributedString: true, requestScroll: false
        ))
        XCTAssertEqual(block.content, final)
        XCTAssertEqual(other.content, "别的消息原文")
        XCTAssertEqual(vm.messages.count, 2)
    }

    func testFinalWhileSuspendedIsFullTextAndFlushedWithCacheRequest() {
        let (vm, message, block, run) = makeBlock("")
        vm.setStreamingUIUpdatesSuspended(true)
        let final = String(repeating: "完整尾部👩‍💻\n", count: 300)
        // Full raw text is persisted/visible immediately even before resume.
        XCTAssertTrue(vm.commitStreamingDisplayFinal(
            runToken: run, messageId: message.id, blockId: block.id,
            text: final, parsedMarkdown: nil, cacheAttributedString: true, requestScroll: false
        ))
        XCTAssertEqual(block.content.utf8.elementsEqual(final.utf8), true)
        XCTAssertGreaterThan(vm.streamingDisplayCoordinator.deferredCount, 0)
        vm.setStreamingUIUpdatesSuspended(false)
        XCTAssertEqual(block.content, final)
        // Flush clears the deferred entry; the off-main AST rebuild may still
        // be in flight or complete immediately, neither path truncates text.
        XCTAssertEqual(vm.streamingDisplayCoordinator.deferredCount, 0)
        XCTAssertEqual(block.content.utf8.count, final.utf8.count)
    }

    func testStaleResetClearsPriorGenerationAndFutureWritesCannotResurrect() {
        let (vm, message, block, oldRun) = makeBlock("")
        _ = vm.submitStreamingTextBlockContent(
            runToken: oldRun, messageId: message.id, blockId: block.id,
            text: "旧代", cacheAttributedString: true, requestScroll: true
        )
        let after = vm.resetStreamingDisplayState(reason: "xctest-clear")
        XCTAssertFalse(vm.isDisplayTokenCurrent(oldRun))
        XCTAssertTrue(vm.isDisplayTokenCurrent(after))
        XCTAssertFalse(vm.commitStreamingDisplayFinal(
            runToken: oldRun, messageId: message.id, blockId: block.id,
            text: "旧代迟到终态", parsedMarkdown: nil, cacheAttributedString: true, requestScroll: false
        ))
        XCTAssertNotEqual(block.content, "旧代迟到终态")
    }

    func testPrivacyHandleGenerationAdvanceRejectsEvenCurrentRunToken() {
        let vm = makeVM()
        let sid = "r20-display-privacy-" + UUID().uuidString
        vm.sessionId = sid
        let handle = SessionGenerationStore.shared.current(domain: .persistent, id: sid)
        let run = vm.beginStreamingDisplayRun(sessionHandle: handle)
        XCTAssertTrue(vm.isDisplayTokenCurrent(run))
        _ = SessionGenerationStore.shared.advance(domain: .persistent, id: sid)
        XCTAssertFalse(vm.isDisplayTokenCurrent(run),
                       "Synchronous R20Core generation gate must reject expired handle")
        SessionGenerationStore.shared.remove(domain: .persistent, id: sid)
    }

    func testSmoothDripTailAndCancelAreThreadIndependent() {
        let drip = R20SmoothTextDrip()
        let raw = "a🙂中文👩‍💻e\u{301}" + String(repeating: "最终尾字", count: 80)
        drip.update(raw)
        drip.finish()
        var output = ""
        while let piece = drip.advanceForTick() { output = piece }
        XCTAssertEqual(output, raw)
        XCTAssertTrue(output.utf8.elementsEqual(raw.utf8))
        drip.cancel()
        XCTAssertNil(drip.advanceForTick())
        XCTAssertTrue(drip.read().cancelled)
    }

    func testPreferenceHubSnapshotsUserDefaultsAndMidturnUpdate() {
        let suite = "R20DisplayXCTest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = StreamingDisplayPreferenceHub(defaults: defaults)
        XCTAssertFalse(hub.current.ttsEnabled)
        defaults.set(true, forKey: StreamingDisplayPreferenceHub.ttsDefaultsKey)
        hub.refresh()
        XCTAssertTrue(hub.current.ttsEnabled)
        defaults.set(false, forKey: StreamingDisplayPreferenceHub.ttsDefaultsKey)
        hub.refresh()
        XCTAssertFalse(hub.current.ttsEnabled)
    }

    func testToolPreviewIndependentSlotsSharedBudgetAndExactFinal() {
        var policy = ToolPreviewFrameCoalescer<String>()
        let first = policy.submit(slot: "tool-A", kind: .fileMutation, payload: "write A", at: 0)
        XCTAssertEqual(first?.payload, "write A")
        // Another slot can emit after the shared frame interval even while A's
        // own 1s file throttle is still closed.
        XCTAssertNil(policy.submit(slot: "tool-A", kind: .fileMutation, payload: "A more", at: 0.07))
        XCTAssertEqual(policy.submit(slot: "tool-B", kind: .standard, payload: "shell B", at: 0.08)?.payload, "shell B")
        let full = String(repeating: "原始完整参数🙂", count: 2000)
        let terminal = policy.finish(slot: "tool-A", payload: full, at: 0.081)
        XCTAssertEqual(terminal.payload, full)
        XCTAssertTrue(terminal.isFinal)
    }

    func testTopScrollHoldImmediateAndNeighborAnchorCorrection() {
        var hold = StreamingTopScrollCoordinator()
        XCTAssertTrue(hold.canStreamingFollow)
        let epoch = hold.followEpoch
        _ = hold.shouldScrollToTop()
        XCTAssertFalse(hold.canStreamingFollow)
        XCTAssertFalse(hold.isCurrentFollow(epoch))
        hold.didScrollToTop()
        XCTAssertFalse(hold.canStreamingFollow)
        hold.manualJumpToBottom()
        XCTAssertTrue(hold.canStreamingFollow)
        typealias P = ScrollViewportAnchorPolicy
        let id1 = MessageListItem.wholeMessage(UUID()), id2 = MessageListItem.wholeMessage(UUID())
        let before = [P.ItemPosition(item: id1, minY: 0, height: 100),
                      P.ItemPosition(item: id2, minY: 100, height: 100)]
        let anchor = P.capture(items: before, viewportMinY: 120, offsetY: 120)
        let after = [P.ItemPosition(item: id1, minY: 0, height: 180),
                     P.ItemPosition(item: id2, minY: 180, height: 100)]
        let corrected = P.correction(after: after, anchor: anchor!, minOffsetY: -50, maxOffsetY: 400)
        XCTAssertEqual(corrected?.targetOffsetY, 200)
    }
}
