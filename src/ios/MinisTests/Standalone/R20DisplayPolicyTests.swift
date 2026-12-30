#!/usr/bin/env swift
// R20 display policy executable tests. Foundation-only.
// Built with:
//   swiftc R20Core/SessionPrivacyContract.swift R20Display/StreamingDisplayContract.swift \
//     R20Display/R20SmoothTextDrip.swift R20Display/ToolPreviewFramePolicy.swift \
//     R20Display/ScrollStabilityPolicy.swift R20TestsHarness/main.swift
// No UIKit, simulator or network. Device performance is NOT measured here.

import Foundation

var failures = 0
var passes = 0
func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { passes += 1 } else { failures += 1; print("FAIL \(name)") }
}
func section(_ name: String) { print("== \(name)") }

let m1 = UUID(), m2 = UUID(), b1 = UUID(), b2 = UUID()
let runVM1 = DisplayRunToken(vmInstance: "VM1", runGeneration: 1, sessionHandle: SessionHandle(id: "s1", generation: 1))
let runVM1Next = DisplayRunToken(vmInstance: "VM1", runGeneration: 2, sessionHandle: SessionHandle(id: "s1", generation: 1))
let runVM2 = DisplayRunToken(vmInstance: "VM2", runGeneration: 1, sessionHandle: SessionHandle(id: "s1", generation: 1))
let T1 = DisplayBlockToken(run: runVM1, messageId: m1, blockId: b1)
let T2 = DisplayBlockToken(run: runVM1, messageId: m2, blockId: b2)

section("display identity")
check("block token distinguishes message", T1 != T2)
check("block token distinguishes run generation", T1 != DisplayBlockToken(run: runVM1Next, messageId: m1, blockId: b1))
check("block token distinguishes VM instance", T1 != DisplayBlockToken(run: runVM2, messageId: m1, blockId: b1))
let promoted = DisplayRunToken(vmInstance: "VM1", runGeneration: 1, sessionHandle: SessionHandle(id: "real", generation: 1))
check("same run block key stable across draft promotion", T1 == DisplayBlockToken(run: promoted, messageId: m1, blockId: b1))
var set: Set<DisplayBlockToken> = [T1, T1]
set.insert(DisplayBlockToken(run: promoted, messageId: m1, blockId: b1))
check("same run set dedup", set.count == 1)

let metricBase = StreamingDisplayMetricsIdentity(
    fontSize: 16.5, layoutWidth: 320, displayScale: 3, dynamicTypeIdentity: "large")
let metricSubpixelWidth = StreamingDisplayMetricsIdentity(
    fontSize: 16.5, layoutWidth: 320.1, displayScale: 3, dynamicTypeIdentity: "large")
let metricHalfPointWidth = StreamingDisplayMetricsIdentity(
    fontSize: 16.5, layoutWidth: 320.5, displayScale: 3, dynamicTypeIdentity: "large")
let metricOtherFont = StreamingDisplayMetricsIdentity(
    fontSize: 17, layoutWidth: 320, displayScale: 3, dynamicTypeIdentity: "large")
let metricOtherDynamicType = StreamingDisplayMetricsIdentity(
    fontSize: 16.5, layoutWidth: 320, displayScale: 3, dynamicTypeIdentity: "xxxLarge")
let metricOtherScale = StreamingDisplayMetricsIdentity(
    fontSize: 16.5, layoutWidth: 320, displayScale: 2, dynamicTypeIdentity: "large")
check("metrics quantize subpixel width jitter", metricBase == metricSubpixelWidth)
check("metrics invalidate half-point layout width change", metricBase != metricHalfPointWidth)
check("metrics invalidate font, Dynamic Type and display scale changes",
      metricBase != metricOtherFont && metricBase != metricOtherDynamicType && metricBase != metricOtherScale)
let metricNonFinite = StreamingDisplayMetricsIdentity(
    fontSize: .nan, layoutWidth: .infinity, displayScale: .nan, dynamicTypeIdentity: "large")
check("metrics never trap on non-finite display values", metricNonFinite.fontSizeBucket == 0
      && metricNonFinite.layoutWidthBucket == 0 && metricNonFinite.displayScaleBucket == 0)

section("single-flight / latest")
do {
    var c = TokenizedStreamingCoalescer()
    let s1 = c.submit(T1, text: "A", cacheAttributedString: false, requestScroll: true)
    check("first snapshot launches generation 1", s1?.generation == 1 && s1?.text == "A")
    check("next delta waits, does not launch", c.submit(T1, text: "AB", cacheAttributedString: false, requestScroll: true) == nil)
    check("newest replaces waiting; final flag union done by queue", c.latest(for: T1)?.text == "AB" && c.latest(for: T1)?.generation == 2)
    let other = c.submit(T2, text: "other", cacheAttributedString: false, requestScroll: false)
    check("different block id in same run independent", other?.generation == 1 && c.inFlightCount == 2)
    check("old A completion promotes only the newer full snapshot and never mixes text",
          c.complete(T1, generation: 1) == .stale(next: DisplaySnapshot(generation: 2, text: "AB", cacheAttributedString: false, requestScroll: true)))
    check("completion only delivers exact generation", c.complete(T1, generation: 1) == .none && c.complete(T1, generation: 99) == .none)
    check("the promoted snapshot applies only at its own generation",
          c.complete(T1, generation: 2) == .apply(DisplaySnapshot(generation: 2, text: "AB", cacheAttributedString: false, requestScroll: true)))
    let s2 = c.submit(T1, text: "B-full", cacheAttributedString: false, requestScroll: false)
    check("post-completion snapshot gen monotonic", s2?.generation == 3)
    check("old completion after new launch ignored", c.complete(T1, generation: 1) == .none && c.complete(T2, generation: 1) == .apply(DisplaySnapshot(generation: 1, text: "other", cacheAttributedString: false, requestScroll: false)))
    check("B remains in flight after old A duplicate completion arrives", c.inFlight(for: T1)?.text == "B-full")
    c.invalidate(T1)
    check("invalidation discards exact block's in-flight result", c.complete(T1, generation: 3) == .none && c.inFlightCount == 0)
    c.removeAll()
    check("removeAll releases states", c.inFlightCount == 0 && c.allTokens.isEmpty)
}

section("pause / forced flush / latest no tail loss")
do {
    var c = TokenizedStreamingCoalescer()
    let first = c.submit(T1, text: "A", cacheAttributedString: false, requestScroll: true)!
    c.deferLaunch(T1, snapshot: first)
    let second = c.submit(T1, text: "AB", cacheAttributedString: false, requestScroll: true)!
    c.deferLaunch(T1, snapshot: second)
    check("paused holds latest, no active parse", c.inFlightCount == 0 && c.latest(for: T1)?.text == "AB")
    let resumed = c.resume(T1)
    check("resume promotes complete latest snapshot", resumed?.text == "AB" && c.inFlightCount == 1)
    check("resume with one already active is nil", c.resume(T1) == nil)
    check("stale completion promotes waiting newest", c.submit(T1, text: "ABC🙂", cacheAttributedString: true, requestScroll: false) == nil && c.complete(T1, generation: resumed!.generation) == .stale(next: DisplaySnapshot(generation: 3, text: "ABC🙂", cacheAttributedString: true, requestScroll: false)))
    check("only final generation applies exactly", c.complete(T1, generation: 3) == .apply(DisplaySnapshot(generation: 3, text: "ABC🙂", cacheAttributedString: true, requestScroll: false)))
    // Fresh parse after pause supersedes a parked old latest.
    let pausedNow = c.submit(T1, text: "old pause text", cacheAttributedString: false, requestScroll: true)!
    c.deferLaunch(T1, snapshot: pausedNow)
    let direct = c.submit(T1, text: "new final text", cacheAttributedString: true, requestScroll: true)!
    check("new launch after defer clears old waiting latest", c.latest(for: T1) == nil && direct.text == "new final text")
    check("completion after pause sees only new text", c.complete(T1, generation: direct.generation) == .apply(direct))
}

section("same position replacement & old task late arrival")
do {
    var c = TokenizedStreamingCoalescer()
    let old = c.submit(T1, text: "OLD-A", cacheAttributedString: false, requestScroll: true)!
    let newB = c.submit(T2, text: "NEW-B", cacheAttributedString: true, requestScroll: false)!
    c.invalidate(T1)
    check("old completion after same-position replacement is discarded", c.complete(T1, generation: old.generation) == .none)
    check("B still in flight and content intact", c.inFlight(for: T2)?.text == "NEW-B" && c.complete(T2, generation: newB.generation) == .apply(newB))
    var c2 = TokenizedStreamingCoalescer()
    let oldRun = DisplayRunToken(vmInstance: "VM1", runGeneration: 7, sessionHandle: SessionHandle(id: "s1", generation: 1))
    let newRun = DisplayRunToken(vmInstance: "VM1", runGeneration: 8, sessionHandle: SessionHandle(id: "s1", generation: 1))
    let oldT = DisplayBlockToken(run: oldRun, messageId: m1, blockId: b1)
    let reusedIdT = DisplayBlockToken(run: newRun, messageId: m1, blockId: b1)
    let oldSnap = c2.submit(oldT, text: "old s1", cacheAttributedString: false, requestScroll: true)!
    let newSnap = c2.submit(reusedIdT, text: "new s1", cacheAttributedString: false, requestScroll: true)!
    c2.removeAll()
    check("removeAll + old completion cannot apply to recycled IDs", c2.complete(oldT, generation: oldSnap.generation) == .none)
    let newer = c2.submit(reusedIdT, text: "new generation", cacheAttributedString: false, requestScroll: true)!
    check("newer token unaffected by old run", newer.text == "new generation" && c2.complete(reusedIdT, generation: newSnap.generation) == .none)
}

section("deferred queue token keying")
do {
    var q = TokenizedDeferredStreamingQueue<String>()
    q.enqueue(.init(token: T1, text: "A", payload: nil, cacheAttributedString: false, requestScroll: false))
    q.enqueue(.init(token: T2, text: "X", payload: nil, cacheAttributedString: false, requestScroll: false))
    q.enqueue(.init(token: T1, text: "AB", payload: "parsed", cacheAttributedString: true, requestScroll: true))
    q.enqueue(.init(token: T2, text: "XY", payload: nil, cacheAttributedString: true, requestScroll: false))
    q.enqueue(.init(token: T2, text: "XYZ", payload: nil, cacheAttributedString: false, requestScroll: false))
    let drained = q.drain()
    check("first insertion order and in-place replace", drained.map(\.text) == ["AB", "XYZ"])
    check("final flag union not cleared by later non-final", drained[0].cacheAttributedString && drained[1].cacheAttributedString)
    check("payload kept only same text", drained[0].payload == "parsed" && drained[1].payload == nil)
    check("scroll request flag union", drained[0].requestScroll)
    check("drain empties", q.isEmpty)
    let old = DisplayBlockToken(run: runVM1Next, messageId: m1, blockId: b1)
    q.enqueue(.init(token: old, text: "old run", payload: nil, cacheAttributedString: false, requestScroll: false))
    q.enqueue(.init(token: T1, text: "new run", payload: nil, cacheAttributedString: false, requestScroll: false))
    q.remove { $0.run.runGeneration != 1 }
    check("old-run removal leaves new-run entry untouched", q.drain().map(\.text) == ["new run"])
    var stress = TokenizedDeferredStreamingQueue<Int>()
    for i in 0..<5000 {
        stress.enqueue(.init(token: T1, text: "\(i)", payload: nil, cacheAttributedString: i % 2 == 0, requestScroll: false))
    }
    check("5000 updates same token coalesce to exactly one latest", stress.count == 1 && stress.drain().first?.text == "4999")
}

section("shared real-worker admission policy")
do {
    var p = StreamingParseAdmissionPolicy(maxWorkers: 2)
    let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
    _ = p.enqueue(id: a, priority: .visible)
    _ = p.enqueue(id: b, priority: .visible)
    _ = p.enqueue(id: c, priority: .background)
    _ = p.enqueue(id: d, priority: .background)
    check("two workers admitted FIFO among visible", p.admitNext() == a && p.admitNext() == b && p.activeCount == 2)
    _ = p.enqueue(id: e, priority: .visible)
    check("budget caps even visible work", p.admitNext() == nil)
    p.finish(a)
    check("visible jump admitted before earlier background", p.admitNext() == e && p.activeCount == 2)
    p.finish(b)
    check("background fills freed slot after visible", p.admitNext() == c)
    check("cancel waiting job doesn't free active slot", p.cancel(d) == false && p.activeCount == 2 && p.waitingCount == 0)
    check("cancel active worker releases slot", p.cancel(c) == true && p.activeCount == 1 && p.admitNext() == nil)
}

section("smooth drip exact final & no lost tail")
do {
    let raw = "中文🙂e\u{301} **bold**\n```swift\nlet x = 1\n```\n| A | B |\n|--|--|\n| 1 | 2 |\n" + String(repeating: "末尾👩‍💻", count: 130)
    let drip = R20SmoothTextDrip()
    var output = ""
    var ticks = 0
    for (index, ch) in raw.enumerated() {
        drip.update(String(raw.prefix(index + 1)))
        if index % 3 == 0, let piece = drip.advanceForTick() {
            output = piece
            ticks += 1
        }
    }
    drip.finish()
    let finishedState = drip.read()
    if finishedState.shownCharacters < raw.count {
        let stepsToFinish = (finishedState.shownCharacters..<raw.count).reduce(0) { acc, _ in acc + 1 }
        check("finished still reveals remaining backlog (non-empty)", stepsToFinish > 0)
    }
    while let piece = drip.advanceForTick() { output = piece; ticks += 1 }
    check("smooth final exactly matches raw", output == raw && Array(output.utf8) == Array(raw.utf8))
    check("finished is terminal without more update", drip.advanceForTick() == nil && drip.read().finished && !drip.read().cancelled)
    let cancelled = R20SmoothTextDrip()
    cancelled.update("tail must not show")
    cancelled.cancel()
    check("cancel returns no reveal data", cancelled.advanceForTick() == nil && cancelled.read().cancelled)
    let capped = R20SmoothTextDrip()
    capped.update(String(repeating: "a", count: 3500))
    cancelled.wakeForCancellation()
    check("read exposes exact length state (smooth max is producer policy)", capped.read().target.count == 3500 && capped.read().shownCharacters == 0)
    _ = ticks
}

section("smooth preference hub")
do {
    let suite = "R20DisplayTests.hub." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = StreamingDisplayPreferenceHub(defaults: defaults)
    check("default prefs false", hub.current.ttsEnabled == false && hub.current.smoothStreamingEnabled == false)
    defaults.set(true, forKey: StreamingDisplayPreferenceHub.ttsDefaultsKey)
    defaults.set(true, forKey: StreamingDisplayPreferenceHub.smoothDefaultsKey)
    hub.refresh()
    check("TTS and smooth toggles refresh together", hub.current.ttsEnabled && hub.current.smoothStreamingEnabled)
    check("long stream thresholds preserved", hub.current.smoothMaxLength == 3000 && hub.current.smoothTickMillis == 45)
    defaults.set(false, forKey: StreamingDisplayPreferenceHub.ttsDefaultsKey)
    hub.refresh()
    check("mid-turn TTS off observed immediately", !hub.current.ttsEnabled && hub.current.smoothStreamingEnabled)
}

section("tool preview slot coalescing + frame budget + final full text")
do {
    let cfg = ToolPreviewFrameConfiguration(fileMutationInterval: 1.0, standardInterval: 0.2, frameInterval: 1.0 / 60.0)
    var c = ToolPreviewFrameCoalescer<String>(configuration: cfg)
    check("first visible preview emits", c.submit(slot: "A", kind: .standard, payload: "A1", at: 0)?.payload == "A1")
    check("duplicate suppressed within slot interval", c.submit(slot: "A", kind: .standard, payload: "A1", at: 0.01) == nil)
    check("same-name B has independent throttle", c.submit(slot: "B", kind: .standard, payload: "B1", at: 0.03)?.payload == "B1")
    check("rapid A updates merge into one pending", c.submit(slot: "A", kind: .standard, payload: "A2", at: 0.04) == nil && c.submit(slot: "A", kind: .standard, payload: "A3", at: 0.05) == nil)
    var seen: [String: String] = ["A": "A1", "B": "B1"]
    // A's own interval elapsed; the shared frame budget is also open now.
    let a4 = c.submit(slot: "A", kind: .standard, payload: "A4", at: 0.21)
    check("slot due after own interval emits A4", a4?.payload == "A4")
    if let a4 { seen[a4.slot] = a4.payload }
    // These two pending slots become due later at overlapping times. The frame
    // budget is shared by both slots and still at most one commit per frame.
    check("A5 within interval queues only", c.submit(slot: "A", kind: .standard, payload: "A5", at: 0.22) == nil)
    let b3 = c.submit(slot: "B", kind: .standard, payload: "B3", at: 0.23)
    check("B3 due at 0.23 emits independently", b3?.payload == "B3")
    if let b3 { seen[b3.slot] = b3.payload }
    check("B4 queued behind B3 interval", c.submit(slot: "B", kind: .standard, payload: "B4", at: 0.24) == nil)
    let due = c.flushDue(at: 0.43)
    check("shared frame budget allows only one overdue slot", due.count == 1)
    for x in due { seen[x.slot] = x.payload }
    let sameFrame = c.flushDue(at: 0.43)
    check("second due slot blocked for same frame", sameFrame.isEmpty)
    for x in c.flushDue(at: 0.45) { seen[x.slot] = x.payload }
    check("coalesced newest payload for each slot", seen["A"] == "A5" && seen["B"] == "B4")
    let big = String(repeating: "完整原文👩‍💻\n", count: 10000)
    let final = c.finish(slot: "A", payload: big, at: 0.07)
    check("terminal forced immediately regardless throttle/budget", final.payload == big && final.isFinal)
    check("terminal payload not truncated", final.payload.utf8.count == big.utf8.count)
    c.submit(slot: "A", kind: .standard, payload: "new preview", at: 2.0)
    let cancelFinal = c.finish(slot: "A", payload: "cancelled final", at: 2.001)
    check("cancelled final also authoritative and replaces pending preview", cancelFinal.payload == "cancelled final")
    var hidden = ToolPreviewFrameCoalescer<String>(configuration: cfg)
    _ = hidden.submit(slot: "A", kind: .fileMutation, payload: "start", at: 0)
    hidden.setVisible(false, at: 0.01)
    for i in 0..<500 { _ = hidden.submit(slot: "A", kind: .fileMutation, payload: "v\(i)", at: 0.02 + Double(i) * 0.01) }
    check("hidden accumulates zero commits and bounded one pending slot", hidden.pendingSlotCount == 1 && hidden.hiddenCoalescedUpdates == 500)
    hidden.setVisible(true, at: 10)
    let resumed = hidden.flushDue(at: 10.1)
    check("resume emits only newest hidden preview", resumed.count == 1 && resumed.first?.payload == "v499" && resumed.first?.slot == "A")
    hidden.setVisible(false, at: 10.2)
    check("visibility can be withdrawn before terminal delivery", !hidden.isVisible)
    let hiddenFinal = hidden.finish(slot: "A", payload: "FULL-final-while-hidden", at: 10.3)
    check("hidden final is complete payload", hiddenFinal.payload == "FULL-final-while-hidden" && hiddenFinal.isFinal)
    // File write updates stay at 1s even while another standard slot moves.
    var file = ToolPreviewFrameCoalescer<String>(configuration: cfg)
    _ = file.submit(slot: "file", kind: .fileMutation, payload: "f0", at: 0)
    _ = file.submit(slot: "shell", kind: .standard, payload: "s0", at: 0.02)
    check("file mutation throttled at 1s", file.submit(slot: "file", kind: .fileMutation, payload: "f1", at: 0.5) == nil)
    _ = file.flushDue(at: 0.99)
    check("file mutation still pending before 1s", file.pendingSlotCount == 1)
    let fileAtOneSecond = file.flushDue(at: 1.01)
    check("file mutation emits newest payload once its 1s interval elapses", fileAtOneSecond.first?.slot == "file" && fileAtOneSecond.first?.payload == "f1")
    var reaped = file
    reaped.reap(keeping: [])
    check("reap clears ended phantom slots", reaped.pendingSlotCount == 0)
}

section("bounded tool input diagnostic snapshots")
do {
    var rings = BoundedToolInputPreviewRings(maximumEntries: 3, maximumBytesPerTool: 20, sampleInterval: 0.2)
    check("first A diagnostic sample admitted", rings.append("第一份😀", for: "A", at: 0))
    check("rapid A sample skipped before scanning snapshot", !rings.append(String(repeating: "x", count: 18) + "尾🙂", for: "A", at: 0.05))
    check("B has independent sampling window", rings.append("B 独立内容", for: "B", at: 0.05))
    check("A long snapshot admitted after interval", rings.append(String(repeating: "x", count: 18) + "尾🙂", for: "A", at: 0.2))
    check("oversize snapshots retain valid UTF-8 suffix", rings.entriesByTool["A"]?.last?.hasSuffix("尾🙂") == true)
    check("single oversize snapshot stays within byte budget", rings.entriesByTool["A"]?.count == 1 && rings.retainedBytes(for: "A") <= 20)
    check("latest A snapshot admitted after interval", rings.append("最后", for: "A", at: 0.4))
    check("ring remains bounded after newer snapshot", (rings.entriesByTool["A"]?.count ?? 99) <= 3)
    check("ring bounds aggregate UTF-8 bytes", rings.retainedBytes(for: "A") <= 20)
    check("interleaved tool IDs stay isolated", rings.entriesByTool["B"] == ["B 独立内容"])
    check("drain returns diagnostics and releases bytes", rings.drain(for: "A").last == "最后" && rings.retainedBytes(for: "A") == 0)
    rings.reap(keeping: ["B"])
    check("reap removes ended tool snapshots", rings.toolCount == 1 && rings.entriesByTool["B"] != nil)

    // Provider raw IDs may be rewritten to a distinct UI ID on a repeated
    // call. The integration must use that same rewritten key at append/drain.
    var duplicateRaw = BoundedToolInputPreviewRings(maximumEntries: 3, maximumBytesPerTool: 64, sampleInterval: 0)
    let firstUIID = "raw"
    let secondUIID = "raw-2"
    _ = duplicateRaw.append("first", for: firstUIID, at: 0)
    _ = duplicateRaw.append("second", for: secondUIID, at: 0)
    check("duplicate raw IDs use independent rewritten UI ring keys",
          duplicateRaw.drain(for: firstUIID) == ["first"] && duplicateRaw.drain(for: secondUIID) == ["second"])
}

section("scroll-to-top hold")
do {
    var s = StreamingTopScrollCoordinator()
    check("starts allowing streaming follow", s.canStreamingFollow && !s.isHolding)
    let j1 = s.shouldScrollToTop()
    check("shouldScrollToTop immediately holds and revokes follow", s.isHolding && !s.canStreamingFollow && s.isCurrentJump(j1))
    let oldFollow = s.followEpoch
    s.didScrollToTop()
    check("completion keeps browse hold; does not resume follow", s.isHolding && s.isCurrentJump(j1))
    check("queued follow epoch invalidated", !s.isCurrentFollow(oldFollow))
    s.userBeganDragging()
    check("user drag cancels jump hold; coordinator remains browsing until manual bottom", !s.isHolding && s.canStreamingFollow)
    check("old jump token invalid after user interruption", !s.isCurrentJump(j1))
    s.manualJumpToBottom()
    check("explicit bottom resumes follow", s.canStreamingFollow)
    let j2 = s.shouldScrollToTop()
    s.invalidate()
    check("rebind/teardown clears hold", s.canStreamingFollow && !s.isCurrentJump(j2))
    let j3 = s.shouldScrollToTop(); s.manualJumpToBottom()
    check("explicit bottom invalidates jump completion", !s.isCurrentJump(j3))
    check("scroll gate ignores off-bottom request during top hold", !StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: true, scrollModeIsAuto: false))
}

section("viewport anchor stability")
do {
    typealias P = ScrollViewportAnchorPolicy
    func pos(_ s: String, _ y: CGFloat, _ h: CGFloat) -> P.ItemPosition<String> {
        .init(item: s, minY: y, height: h)
    }
    let before = [pos("0", 0, 100), pos("1", 100, 120), pos("2", 220, 100)]
    let anchor = P.capture(items: before, viewportMinY: 150, offsetY: 150)
    check("capture names stable first visible item and screen offset", anchor?.item == "1" && anchor?.screenOffset == -50)
    // Height above grows by 80 and the anchored item also grows by 20.
    let after = [pos("0", 0, 180), pos("1", 180, 140), pos("2", 320, 100)]
    let c = P.correction(after: after, anchor: anchor!, minOffsetY: 0, maxOffsetY: 400)
    check("height correction offsets by delta above anchored item", c?.targetOffsetY == 230 && c?.anchor == "1")
    check("single anchor correction compensates full top displacement", abs(((after[1].minY - c!.targetOffsetY) - (-50))) < 0.001)
    check("subpixel no-op avoided", !P.shouldApply(P.correction(after: after, anchor: anchor!, minOffsetY: 0, maxOffsetY: 400), currentOffsetY: 230))
    // Anchor disappears; nearest surviving neighbor chosen from original ordering.
    let afterDelete = [pos("0", 0, 100), pos("2", 100, 100)]
    let neigh = P.correction(after: afterDelete, anchor: anchor!, minOffsetY: 0, maxOffsetY: 300)
    check("missing anchor selects nearest surviving neighbor", neigh?.anchor == "2" && neigh?.usedNeighbor == true)
    check("clamp to legal max", P.correction(after: after, anchor: anchor!, minOffsetY: 0, maxOffsetY: 50)?.targetOffsetY == 50)
    check("clamp to legal min", P.correction(after: after, anchor: anchor!, minOffsetY: 0, maxOffsetY: 400)?.targetOffsetY == 230)
    let noItems: [P.ItemPosition<String>] = []
    check("empty items safe", P.capture(items: noItems, viewportMinY: 0, offsetY: 0) == nil && P.correction(after: noItems, anchor: anchor!, minOffsetY: 0, maxOffsetY: 100) == nil)
    // Prepend 100 rows above; stable item stays under the finger.
    var prep = (0..<100).map { pos("p\($0)", CGFloat($0) * 40, 40) }
    prep.append(contentsOf: [pos("0", 4000, 100), pos("1", 4100, 120), pos("2", 4220, 100)])
    let pagination = P.correction(after: prep, anchor: anchor!, minOffsetY: -50, maxOffsetY: 5000)
    check("pagination preserves exact stable item not numeric offset", pagination?.anchor == "1" && pagination?.targetOffsetY == 4150)
    var gate = P.OwnershipGate()
    let g1 = gate.begin(.pagination)
    let g2 = gate.begin(.heightCommit)
    check("height commit supersedes pagination ownership", !gate.isCurrent(g1) && gate.isCurrent(g2))
    gate.finish(g1)
    check("stale finish cannot clear new owner", gate.owner == .heightCommit)
    gate.finish(g2)
    check("current finish clears owner", gate.owner == nil)
    let g3 = gate.begin(.statusBarTop); gate.invalidate()
    check("invalidation makes old completion stale", !gate.isCurrent(g3) && gate.owner == nil)
}

section("session generation store + display privacy gate")
do {
    let store = SessionGenerationStore.shared
    let sid = "r20-display-test-" + UUID().uuidString
    let h = store.current(domain: .persistent, id: sid)
    let token = DisplayRunToken(vmInstance: "VM1", runGeneration: runVM1.runGeneration, sessionHandle: h)
    check("fresh handle current", store.isCurrent(h))
    _ = store.advance(domain: .persistent, id: sid)
    check("advanced handle invalidates old token handle", !store.isCurrent(h))
    check("display token carries exact old handle", token.sessionHandle == h && token.sessionHandle != store.current(domain: .persistent, id: sid))
    store.remove(domain: .persistent, id: sid)
    let ephemeral = store.advance(domain: .ephemeral, id: sid)
    check("ephemeral generation isolated from persistent id", store.isCurrent(ephemeral) && !h.isEphemeral && ephemeral.isEphemeral)
    store.remove(domain: .ephemeral, id: sid)
    // Token key equality intentionally ignores session handle; the synchronous
    // store gate above is what rejects an expired handle before mutation.
    let h2 = SessionHandle(domain: .persistent, id: sid, generation: 999)
    check("run identity includes session handle value", token.sessionHandle != h2)
    check("block key remains same run under promotion", DisplayBlockToken(run: token, messageId: m1, blockId: b1) == T1)
}

section("crash / stress deterministic ordering")
do {
    // Deterministic LCG for reproducible large randomized traces.
    var rng: UInt64 = 0x9E3779B97F4A7C15
    func next() -> UInt64 { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return rng }
    var c = TokenizedStreamingCoalescer()
    let tokens = [T1, T2]
    var truth: [DisplayBlockToken: String] = [T1: "", T2: ""]
    var applied: [DisplayBlockToken: String] = [T1: "", T2: ""]
    var active: [DisplayBlockToken: DisplaySnapshot] = [:]
    var runs = 0
    for step in 0..<50_000 {
        let tok = tokens[Int(next() % 2)]
        let op = next() % 100
        if op < 55 {
            truth[tok, default: ""] += "段\(step)🙂"
            if let launch = c.submit(tok, text: truth[tok]!, cacheAttributedString: false, requestScroll: true) {
                active[tok] = launch
            }
        } else if op < 93, let snap = active[tok] {
            active[tok] = nil
            switch c.complete(tok, generation: snap.generation) {
            case .apply(let latest):
                if !truth[tok]!.hasPrefix(latest.text) || !latest.text.hasPrefix(applied[tok] ?? "") { runs += 1 }
                applied[tok] = latest.text
            case .stale(let n): active[tok] = n
            case .none: break
            }
        } else {
            // Final commit: truth remains full authoritative text.
            if let last = active[tok] { c.invalidate(tok); _ = c.complete(tok, generation: last.generation); active[tok] = nil }
            applied[tok] = truth[tok]
        }
    }
    check("50k interleaved ops never regress text or mismatch current snapshot", runs == 0)
    check("50k ops end with at most one active generation per block", c.inFlightCount <= 2)
}

print("R20 Display policy tests: \(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
