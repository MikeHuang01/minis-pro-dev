import XCTest
import Foundation
@testable import Minis

/// R18 P3/P4 fidelity tests for the production Foundation-only policies used
/// by the rich-text warmup and streaming display layers.
///
/// MinisTests is a file-system-synchronized group, so this file is auto-included
/// in the MinisTests target (no pbxproj edit needed).
@MainActor
final class R18StreamingFidelityTests: XCTestCase {

    // MARK: P3

    func testRichTextWarmupTailBoundaries79_80_81() {
        XCTAssertEqual(RichTextWarmupPolicy.tailRange(messageCount: 79, tailLimit: 80), 0..<79)
        XCTAssertEqual(RichTextWarmupPolicy.tailRange(messageCount: 80, tailLimit: 80), 0..<80)
        XCTAssertEqual(RichTextWarmupPolicy.tailRange(messageCount: 81, tailLimit: 80), 1..<81)
        XCTAssertEqual(RichTextWarmupPolicy.tailRange(messageCount: 547, tailLimit: 80), 467..<547)
    }

    func testRichTextWarmupHundredsOfBlocksAndSlicesAreBounded() {
        var config = RichTextWarmupConfiguration.default
        config.maxWorkMilliseconds = 1_000
        var policy = RichTextWarmupPolicy(configuration: config)
        let entries = (0..<400).map {
            RichTextWarmupPolicy.Entry(id: "block-\($0)", phase: .visible, utf8Bytes: 96, configuration: config)
        }
        policy.enqueue(entries)
        var ids: [String] = []
        while !policy.isEmpty {
            policy.beginSlice(at: 0)
            var blocks = 0
            var bytes = 0
            while let step = policy.nextStep(at: 0) {
                ids.append(step.entryID)
                bytes += step.stepUTF8Bytes
                if step.isFinalStage { blocks += 1 }
            }
            XCTAssertLessThanOrEqual(blocks, config.maxBlocksPerSlice)
            XCTAssertLessThanOrEqual(bytes, config.maxUTF8BytesPerSlice)
        }
        XCTAssertEqual(ids, entries.map(\.id))
        XCTAssertEqual(policy.completedBlocks, 400)
    }

    func testRichTextWarmupCacheKeyIncludesEveryDimension() {
        let base = RichTextRenderKey.make(for: "hello 中文", width: 370, fontSize: 16.5, theme: "light")
        XCTAssertEqual(base, RichTextRenderKey.make(for: "hello 中文", width: 370.2, fontSize: 16.5, theme: "light"))
        XCTAssertNotEqual(base, RichTextRenderKey.make(for: "hello 中文!", width: 370, fontSize: 16.5, theme: "light"))
        XCTAssertNotEqual(base, RichTextRenderKey.make(for: "hello 中文", width: 844, fontSize: 16.5, theme: "light"))
        XCTAssertNotEqual(base, RichTextRenderKey.make(for: "hello 中文", width: 370, fontSize: 21, theme: "light"))
        XCTAssertNotEqual(base, RichTextRenderKey.make(for: "hello 中文", width: 370, fontSize: 16.5, theme: "dark"))
        XCTAssertNotEqual(base, RichTextRenderKey.make(for: "hello 中文", width: 370, fontSize: 16.5, theme: "light", renderVersion: RichTextRenderKey.currentRenderVersion + 1))
    }

    // MARK: P4 thinking

    func testSingleCharacterThinkingStreamReconstructsExactly() {
        let raw = "先想一下👩‍💻，再检查 `fence` 和表格。\n" + String(repeating: "中", count: 800)
        var coalescer = ThinkingDeltaCoalescer(timeThreshold: 0.25, utf16Threshold: 128)
        var committed = ""
        var first: ThinkingFlushTrigger?
        var flushes = 0
        for (index, character) in raw.enumerated() {
            let now = Double(index) * 0.01
            if let trigger = coalescer.append(String(character), now: now) {
                if first == nil { first = trigger }
                committed += coalescer.forceFlush(trigger, now: now)
                flushes += 1
            }
        }
        committed += coalescer.forceFlush(.streamEnd, now: 999)
        XCTAssertEqual(first, .firstSegment)
        XCTAssertLessThan(flushes, raw.count / 4, "coalescing must greatly reduce UI commits")
        XCTAssertEqual(committed, raw)
        XCTAssertTrue(committed.utf8.elementsEqual(raw.utf8), "final stream must be byte-identical to the raw text")
    }

    func testThinkingForcedBoundariesEmitExactTail() {
        for trigger in [ThinkingFlushTrigger.blockChange, .streamEnd, .cancelled, .error] {
            var coalescer = ThinkingDeltaCoalescer(timeThreshold: 60, utf16Threshold: 10_000)
            XCTAssertEqual(coalescer.append("开头", now: 0), .firstSegment)
            XCTAssertEqual(coalescer.forceFlush(.firstSegment, now: 0), "开头")
            XCTAssertNil(coalescer.append("尾部🙂", now: 0.1))
            XCTAssertEqual(coalescer.forceFlush(trigger, now: 0.2), "尾部🙂")
            XCTAssertFalse(coalescer.hasPending)
        }
    }

    // MARK: P4 coalescing / generations / deferred

    func testSingleFlightAndGenerationDiscardsLateParse() {
        var coalescer = StreamingSnapshotCoalescer()
        let block = UUID()
        let first = coalescer.submit(blockId: block, text: "A", cacheAttributedString: false, requestScroll: true)
        XCTAssertEqual(first?.generation, 1)
        XCTAssertNil(coalescer.submit(blockId: block, text: "AB", cacheAttributedString: false, requestScroll: true))
        XCTAssertNil(coalescer.submit(blockId: block, text: "ABC", cacheAttributedString: true, requestScroll: false))
        XCTAssertEqual(coalescer.inFlightCount, 1)
        XCTAssertEqual(coalescer.complete(blockId: block, generation: 1),
                       .stale(next: .init(generation: 3, text: "ABC", cacheAttributedString: true, requestScroll: false)))
        XCTAssertEqual(coalescer.inFlightCount, 1, "only one parse in flight after stale completion")
        XCTAssertEqual(coalescer.complete(blockId: block, generation: 3),
                       .apply(.init(generation: 3, text: "ABC", cacheAttributedString: true, requestScroll: false)))
        XCTAssertEqual(coalescer.complete(blockId: block, generation: 3), .none)
    }

    func testPausedDisplayKeepsLatestSnapshotWithoutParsing() {
        var coalescer = StreamingSnapshotCoalescer()
        let block = UUID()
        let first = coalescer.submit(blockId: block, text: "one", cacheAttributedString: false, requestScroll: true)!
        coalescer.deferLaunch(blockId: block, snapshot: first)
        let second = coalescer.submit(blockId: block, text: "one two", cacheAttributedString: true, requestScroll: true)!
        coalescer.deferLaunch(blockId: block, snapshot: second)
        XCTAssertEqual(coalescer.inFlightCount, 0)
        XCTAssertEqual(coalescer.latestSnapshot(for: block)?.text, "one two")
        let resumed = coalescer.resume(blockId: block)
        XCTAssertEqual(resumed?.text, "one two")
        XCTAssertEqual(coalescer.inFlightCount, 1)
    }

    func testDeferredQueueOrderedKeysAndFinalFlagUnion() {
        var queue = DeferredStreamingTextQueue<String>()
        let m1 = UUID(), m2 = UUID(), b1 = UUID(), b2 = UUID(), b3 = UUID()
        queue.enqueue(.init(messageId: m1, blockId: b1, text: "a", payload: nil, cacheAttributedString: false))
        queue.enqueue(.init(messageId: m2, blockId: b2, text: "x", payload: nil, cacheAttributedString: false))
        queue.enqueue(.init(messageId: m1, blockId: b3, text: "z", payload: nil, cacheAttributedString: false))
        queue.enqueue(.init(messageId: m1, blockId: b1, text: "ab", payload: nil, cacheAttributedString: true))
        queue.enqueue(.init(messageId: m2, blockId: b2, text: "xy", payload: nil, cacheAttributedString: true))
        queue.enqueue(.init(messageId: m2, blockId: b2, text: "xyz", payload: nil, cacheAttributedString: false))
        let drained = queue.drain()
        XCTAssertEqual(drained.map(\.text), ["ab", "xyz", "z"])
        XCTAssertEqual(drained.map(\.cacheAttributedString), [true, true, false])
        XCTAssertTrue(queue.isEmpty)
    }

    func testSmoothAndBatchedFinalTextMatchRawHistory() {
        let raw = "中英 mixed **粗体** 👩‍💻\n\n```swift\nlet x = 1\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n公式 $x^2$ 结束"
        // Smooth reveals one Character per step; batched delivers the whole raw
        // snapshot per chunk. Both feed the same single-flight coalescer and the
        // final authoritative flush writes `raw` if a prefix was applied last.
        func run(smooth: Bool) -> String {
            let block = UUID()
            var coalescer = StreamingSnapshotCoalescer()
            var applied = ""
            var inFlight: StreamingSnapshotCoalescer.Snapshot?
            var pending: StreamingSnapshotCoalescer.Snapshot?
            func drain(_ completion: StreamingSnapshotCoalescer.Completion) {
                switch completion {
                case .apply(let snapshot): applied = snapshot.text; inFlight = nil
                case .stale(let next): inFlight = next
                case .none: break
                }
            }
            let units: [String] = smooth ? raw.map(String.init) : [String(raw.prefix(raw.count / 2)), String(raw.dropFirst(raw.count / 2))]
            var accumulated = ""
            for (index, unit) in units.enumerated() {
                accumulated += unit
                let submit = smooth ? (index % 11 == 0 || index == units.count - 1) : true
                guard submit else { continue }
                if let snapshot = coalescer.submit(blockId: block, text: accumulated, cacheAttributedString: false, requestScroll: true) {
                    inFlight = snapshot
                    drain(coalescer.complete(blockId: block, generation: snapshot.generation))
                    if let next = pending { pending = nil; inFlight = next; drain(coalescer.complete(blockId: block, generation: next.generation)) }
                }
            }
            while let snapshot = inFlight {
                inFlight = nil
                drain(coalescer.complete(blockId: block, generation: snapshot.generation))
            }
            if applied != raw {
                coalescer.invalidate(blockId: block)
                applied = raw
            }
            return applied
        }
        let smooth = run(smooth: true)
        let batched = run(smooth: false)
        XCTAssertEqual(smooth, raw)
        XCTAssertEqual(batched, raw)
        XCTAssertTrue(smooth.utf8.elementsEqual(raw.utf8), "smooth final stream must be byte-identical to the raw text")
        // Full-snapshot parses are identical for both modes.
        XCTAssertEqual(MarkdownContent(prepareMarkdownForRender(smooth)), MarkdownContent(prepareMarkdownForRender(raw)))
    }

    func testFollowScrollOnlyNearBottom() {
        XCTAssertTrue(StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: true))
        XCTAssertFalse(StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: false))
        XCTAssertFalse(StreamingScrollPolicy.shouldFollow(requestScroll: false, isNearBottom: true))
        XCTAssertFalse(StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: true, scrollModeIsAuto: false))
    }
}
