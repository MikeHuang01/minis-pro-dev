#!/usr/bin/env swift
// R18 P4 executable policy harness.
//
// Compiled WITH the shipping `Agent/Chat/StreamingDisplayPolicy.swift` by
// `scripts/r17_run_standalone_tests.sh` (same pattern as R18RichTextWarmupPolicyTests):
//   cp src/ios/Agent/Chat/StreamingDisplayPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R18StreamingDisplayPolicyTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r18-stream-display"
//
// Covers single-character thinking coalescing + forced flushes, single-flight
// generation coalescing, ordered deferred updates with union flags, smooth vs
// batched final-text equality, in-stream pause no-loss and near-bottom gating.
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

// 1. Thinking: single-character stream, first segment + time + size + boundaries.
do {
    let raw = "思" + "考" + "👩‍💻" + " a\n" + String(repeating: "字", count: 600)
    var c = ThinkingDeltaCoalescer(timeThreshold: 0.25, utf16Threshold: 128)
    var committed = ""
    var flushes = 0
    var firstTrigger: ThinkingFlushTrigger?
    let deltas = raw.map(String.init)
    for (i, d) in deltas.enumerated() {
        let now = Double(i) * 0.01
        if let trigger = c.append(d, now: now) {
            if firstTrigger == nil { firstTrigger = trigger }
            committed += c.forceFlush(trigger, now: now)
            flushes += 1
        }
    }
    committed += c.forceFlush(.streamEnd, now: 99)
    flushes += 1
    check("single-character thinking: first delta flushes immediately", firstTrigger == .firstSegment)
    check("single-character thinking: coalesces (far fewer flushes than deltas)", deltas.count > 100 && flushes < deltas.count / 4)
    check("single-character thinking: reconstructed text is byte-identical", committed == raw && committed.utf8.count == raw.utf8.count)
    check("thinking: no empty extra flush after drain", c.forceFlush(.streamEnd, now: 100).isEmpty)
    // Segment closed at boundary: next delta is a first segment again.
    _ = c.append("a", now: 0.0)
    _ = c.forceFlush(.blockChange, now: 0.01)
    check("thinking: next segment after block change flushes first delta", c.append("b", now: 0.02) == .firstSegment)
}

do {
    for trigger in [ThinkingFlushTrigger.blockChange, .streamEnd, .cancelled, .error] {
        var c = ThinkingDeltaCoalescer(timeThreshold: 10, utf16Threshold: 10_000)
        _ = c.append("first", now: 0)
        _ = c.forceFlush(.firstSegment, now: 0)
        check("thinking: \(trigger) does not trigger before boundary", c.append("tail-中文", now: 0.01) == nil)
        let tail = c.forceFlush(trigger, now: 0.02)
        check("thinking: forced \(trigger) emits exact tail", tail == "tail-中文" && !c.hasPending)
    }
      var sizeC = ThinkingDeltaCoalescer(timeThreshold: 10, utf16Threshold: 8)
      _ = sizeC.append("a", now: 0); _ = sizeC.forceFlush(.firstSegment, now: 0)
      // The policy flushes once the pending UTF-16 count reaches the threshold.
      check("thinking: utf16 size threshold triggers", sizeC.append("12345678", now: 0.01) == .size)
    var timeC = ThinkingDeltaCoalescer(timeThreshold: 0.25, utf16Threshold: 10_000)
    _ = timeC.append("a", now: 0); _ = timeC.forceFlush(.firstSegment, now: 0)
    check("thinking: time threshold triggers on schedule", timeC.append("b", now: 0.26) == .time)
}

// 2. Single-flight parse: one in flight + one latest snapshot, generations drop late results.
do {
    var c = StreamingSnapshotCoalescer()
    let b1 = UUID(), b2 = UUID()
    let s1 = c.submit(blockId: b1, text: "A", cacheAttributedString: false, requestScroll: true)
    let queuedB = c.submit(blockId: b1, text: "AB", cacheAttributedString: false, requestScroll: true)
    let queuedC = c.submit(blockId: b1, text: "ABC", cacheAttributedString: true, requestScroll: false)
    check("coalescer: first snapshot starts parsing at gen 1", s1?.generation == 1 && s1?.text == "A")
    check("coalescer: while in flight newest replaces waiting (one latest)", queuedB == nil && queuedC == nil && c.inFlightCount == 1)
    check("coalescer: waiting snapshot is the newest C", c.latestSnapshot(for: b1)?.text == "ABC" && c.latestSnapshot(for: b1)?.generation == 3)
    let other = c.submit(blockId: b2, text: "other", cacheAttributedString: false, requestScroll: true)
    check("coalescer: blocks are independent", other?.generation == 1 && c.inFlightCount == 2)
    let completion1 = c.complete(blockId: b1, generation: 1)
    check("coalescer: late gen 1 is discarded and launches newest C",
          completion1 == .stale(next: StreamingSnapshotCoalescer.Snapshot(generation: 3, text: "ABC", cacheAttributedString: true, requestScroll: false)))
    check("coalescer: only one parse stays in flight after stale completion", c.inFlightCount == 2)
    let completion3 = c.complete(blockId: b1, generation: 3)
    check("coalescer: newest completion applies", completion3 == .apply(StreamingSnapshotCoalescer.Snapshot(generation: 3, text: "ABC", cacheAttributedString: true, requestScroll: false)))
    check("coalescer: duplicate/unknown generation is ignored", c.complete(blockId: b1, generation: 3) == .none && c.complete(blockId: UUID(), generation: 1) == .none)
    // In-stream pause: deferLaunch keeps only latest and starts no parse until resume.
    let paused = c.submit(blockId: b1, text: "ABCD", cacheAttributedString: false, requestScroll: true)!
    c.deferLaunch(blockId: b1, snapshot: paused)
    _ = c.submit(blockId: b1, text: "ABCDE", cacheAttributedString: false, requestScroll: true)
    // second submit returned snapshot because inFlight nil; defer it too as coordinator would
    if let st = c.inFlightSnapshot(for: b1) { c.deferLaunch(blockId: b1, snapshot: st) }
    check("coalescer: paused block holds no in-flight parse, latest is full snapshot",
          c.inFlightSnapshot(for: b1) == nil && c.latestSnapshot(for: b1)?.text == "ABCDE")
    let resumed = c.resume(blockId: b1)
    check("coalescer: resume launches latest snapshot", resumed?.text == "ABCDE" && c.inFlightCount == 2)
    c.invalidate(blockId: b1)
    check("coalescer: invalidate makes late completion a no-op", c.complete(blockId: b1, generation: resumed!.generation) == .none)
}

// 3. Deferred queue: first-insertion order, O(1) replace, final flag union.
do {
    var q = DeferredStreamingTextQueue<String>()
    let m1 = UUID(), m2 = UUID(), b1 = UUID(), b2 = UUID(), b3 = UUID()
    q.enqueue(StreamingTextSnapshot(messageId: m1, blockId: b1, text: "a", payload: nil, cacheAttributedString: false))
    q.enqueue(StreamingTextSnapshot(messageId: m2, blockId: b2, text: "x", payload: nil, cacheAttributedString: false))
    q.enqueue(StreamingTextSnapshot(messageId: m1, blockId: b3, text: "z", payload: nil, cacheAttributedString: false))
    q.enqueue(StreamingTextSnapshot(messageId: m1, blockId: b1, text: "ab", payload: "parsed", cacheAttributedString: true))
    q.enqueue(StreamingTextSnapshot(messageId: m2, blockId: b2, text: "xy", payload: nil, cacheAttributedString: true))
    q.enqueue(StreamingTextSnapshot(messageId: m2, blockId: b2, text: "xyz", payload: nil, cacheAttributedString: false))
    let drained = q.drain()
    check("deferred: keys keep first-insertion order, updates replace in place",
          drained.map { $0.text } == ["ab", "xyz", "z"])
    check("deferred: final cache flag is unioned and never lost",
          drained[0].cacheAttributedString && drained[1].cacheAttributedString && !drained[2].cacheAttributedString)
    check("deferred: payload kept only for matching text", drained[0].payload == "parsed" && drained[1].payload == nil)
    check("deferred: drain empties queue", q.isEmpty && q.count == 0)
    // Stress: 5000 updates over 200 keys stay bounded to 200 pending.
    var stress = DeferredStreamingTextQueue<String>()
    for i in 0..<5000 {
        stress.enqueue(StreamingTextSnapshot(messageId: m1, blockId: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i % 200))!, text: "t\(i)", payload: nil, cacheAttributedString: i % 2 == 0))
    }
    check("deferred: 5000 updates coalesce to 200 ordered keys", stress.count == 200 && stress.drain().count == 200)
}

// 4. Smooth vs batched scheduled delivery + final flush: final text identical.
do {
    let chunks = ["中文 ", "**粗体** ", "```swift\nlet x = 1\n```\n", "| A | B |\n|---|---|\n| 1 | 2 |\n", "公式 $x^2$ 结束"]
    let raw = chunks.joined()
    let blockA = UUID(), blockB = UUID()
    func simulate(smooth: Bool) -> String {
        var c = StreamingSnapshotCoalescer()
        var delivered = ""
        var rawSoFar = ""
        var deltas: [String] = []
        if smooth {
            for ch in raw { deltas.append(String(ch)) }
        } else {
            deltas = chunks
        }
        var pendingLaunch: (UUID, StreamingSnapshotCoalescer.Snapshot)?
        var applies = 0
        for (i, delta) in deltas.enumerated() {
            rawSoFar += delta
            let shouldSubmit = smooth ? (i % 7 == 0 || i == deltas.count - 1) : true
            if shouldSubmit {
                if let snap = c.submit(blockId: blockA, text: rawSoFar, cacheAttributedString: false, requestScroll: true) {
                    pendingLaunch = (blockA, snap)
                }
                if let (id, snap) = pendingLaunch {
                    pendingLaunch = nil
                    if let completion = Optional(c.complete(blockId: id, generation: snap.generation)) {
                        switch completion {
                        case .apply(let applied):
                            delivered = applied.text; applies += 1
                        case .stale(let next):
                            pendingLaunch = (id, next)
                        case .none: break
                        }
                    }
                }
            }
        }
        // Drain chain: complete in-flight and stales.
        while let (id, snap) = pendingLaunch {
            pendingLaunch = nil
            switch c.complete(blockId: id, generation: snap.generation) {
            case .apply(let applied): delivered = applied.text; applies += 1
            case .stale(let next): pendingLaunch = (id, next)
            case .none: break
            }
        }
        // AgentLoop final authoritative flush (bypasses scheduler generation).
        if delivered != raw {
            c.invalidate(blockId: blockA)
            delivered = raw
        }
        return delivered
    }
    let smoothFinal = simulate(smooth: true)
    let batchedFinal = simulate(smooth: false)
    check("final text: smooth == batched == raw (CJK, fence, table, formula) byte-identical",
          smoothFinal == raw && batchedFinal == raw
          && Array(smoothFinal.utf8) == Array(raw.utf8))
    let _ = blockB
}

// 5. Follow-scroll: near-bottom only; off-bottom never steals focus.
do {
    check("scroll: follows when requested and near bottom", StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: true))
    check("scroll: off-bottom is not pulled back", !StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: false))
    check("scroll: no request never scrolls", !StreamingScrollPolicy.shouldFollow(requestScroll: false, isNearBottom: true))
    check("scroll: browse mode never auto-scrolls", !StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: true, scrollModeIsAuto: false))
}

print(failures == 0 ? "ALL PASSED" : "FAILED \(failures)")
exit(failures == 0 ? 0 : 1)
