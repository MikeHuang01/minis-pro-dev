#!/usr/bin/env swift
// R18 P3 executable policy harness.
//
// Compiled WITH the shipping `Agent/Chat/RichTextWarmupPolicy.swift` by
// `scripts/r17_run_standalone_tests.sh` (same pattern as R17BackupStreamPolicyTests):
//   cp src/ios/Agent/Chat/RichTextWarmupPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R18RichTextWarmupPolicyTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r18-rich-warmup"
//
// Covers 79/80/81 tail selection, a single message with hundreds of blocks,
// per-slice block/byte/time budgets, staged oversized blocks, pause/resume/
// cancel and every cache-key dimension. Pure Foundation; no UIKit/device claim.
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

// 1. Tail selection matches old Phase 2b exactly.
do {
    let r79 = RichTextWarmupPolicy.tailRange(messageCount: 79, tailLimit: 80)
    let r80 = RichTextWarmupPolicy.tailRange(messageCount: 80, tailLimit: 80)
    let r81 = RichTextWarmupPolicy.tailRange(messageCount: 81, tailLimit: 80)
    let r547 = RichTextWarmupPolicy.tailRange(messageCount: 547, tailLimit: 80)
    check("79 messages: whole tail", r79 == 0..<79 && r79.count == 79)
    check("80 messages: whole tail (boundary)", r80 == 0..<80 && r80.count == 80)
    check("81 messages: newest 80, oldest skipped", r81 == 1..<81 && r81.count == 80)
    check("547 messages: newest 80 only", r547 == 467..<547 && r547.count == 80)
}

// 2. Priority is strict visible -> adjacent -> idle, newest-first inside a phase.
do {
    var p = RichTextWarmupPolicy()
    p.enqueue([
        .init(id: "i1", phase: .idle, utf8Bytes: 10),
        .init(id: "a1", phase: .adjacent, utf8Bytes: 10),
        .init(id: "v1", phase: .visible, utf8Bytes: 10),
        .init(id: "i2", phase: .idle, utf8Bytes: 10),
        .init(id: "a2", phase: .adjacent, utf8Bytes: 10),
        .init(id: "v2", phase: .visible, utf8Bytes: 10),
    ])
    var order: [String] = []
    var now = 0.0
    while !p.isEmpty {
        p.beginSlice(at: now)
        while let step = p.nextStep(at: now) { order.append(step.entryID) }
        now += 1
    }
    check("strict phase order, insertion order within phase",
          order == ["v1", "v2", "a1", "a2", "i1", "i2"])
}

// 3. One message with hundreds of blocks: all scheduled, bounded slices.
do {
    var cfg = RichTextWarmupConfiguration.default
    cfg.maxWorkMilliseconds = 1_000 // isolate block/byte caps from the clock
    cfg.maxBlocksPerSlice = 8
    cfg.maxUTF8BytesPerSlice = 32 * 1024
    var p = RichTextWarmupPolicy(configuration: cfg)
    let entries = (0..<300).map {
        RichTextWarmupPolicy.Entry(id: "b\($0)", phase: .visible, utf8Bytes: 120, configuration: cfg)
    }
    p.enqueue(entries)
    var seen: [String] = []
    var slices = 0
    var maxBlocksInSlice = 0
    var maxBytesInSlice = 0
    while !p.isEmpty {
        p.beginSlice(at: 0)
        var blocksThisSlice = 0
        var bytesThisSlice = 0
        while let step = p.nextStep(at: 0) {
            seen.append(step.entryID)
            bytesThisSlice += step.stepUTF8Bytes
            if step.isFinalStage { blocksThisSlice += 1 }
        }
        maxBlocksInSlice = max(maxBlocksInSlice, blocksThisSlice)
        maxBytesInSlice = max(maxBytesInSlice, bytesThisSlice)
        slices += 1
        check("hundreds: slice \(slices) makes progress", blocksThisSlice > 0 || p.isEmpty)
        if slices > 400 { break }
    }
    check("hundreds: all 300 blocks completed in order", seen == entries.map(\.id) && p.completedBlocks == 300)
    check("hundreds: block cap respected per slice", maxBlocksInSlice <= 8)
    check("hundreds: byte cap respected per slice", maxBytesInSlice <= 32 * 1024)
    check("hundreds: multiple slices used", slices >= 38)
}

// 4. Default 2 ms work cap and configurable override.
do {
    check("default work budget is 2 ms", RichTextWarmupConfiguration.default.maxWorkMilliseconds == 2.0)
    var cfg = RichTextWarmupConfiguration.default
    cfg.maxWorkMilliseconds = 5
    cfg.maxBlocksPerSlice = 100
    cfg.maxUTF8BytesPerSlice = 1_000_000
    var p = RichTextWarmupPolicy(configuration: cfg)
    p.enqueue((0..<10).map { .init(id: "x\($0)", phase: .visible, utf8Bytes: 4, configuration: cfg) })
    p.beginSlice(at: 10.0)
    var steps = 0
    let clock = [10.0, 10.001, 10.002, 10.003, 10.004, 10.005]
    while let _ = p.nextStep(at: clock[min(steps, clock.count - 1)]) { steps += 1; if steps > 10 { break } }
    check("custom 5 ms budget allows five steps at 0..4 ms then stops", steps == 5)
    var p2 = RichTextWarmupPolicy()
    p2.enqueue((0..<10).map { .init(id: "y\($0)", phase: .visible, utf8Bytes: 4) })
    p2.beginSlice(at: 0)
    var steps2 = 0
    let clock2 = [0.0, 0.001, 0.002, 0.003]
    while let _ = p2.nextStep(at: clock2[min(steps2, clock2.count - 1)]) { steps2 += 1; if steps2 > 10 { break } }
    check("default 2 ms budget allows two 1 ms steps then stops", steps2 == 2)
}

// 5. Oversized block is split into stages across slices, never parsed incrementally.
do {
    var cfg = RichTextWarmupConfiguration.default
    cfg.maxWorkMilliseconds = 1
    cfg.oversizedBlockUTF8Bytes = 8 * 1024
    cfg.stageCountForOversizedBlock = 3
    var p = RichTextWarmupPolicy(configuration: cfg)
    let normal = RichTextWarmupPolicy.Entry(id: "small", phase: .visible, utf8Bytes: 100, configuration: cfg)
    let big = RichTextWarmupPolicy.Entry(id: "big", phase: .visible, utf8Bytes: 24 * 1024, configuration: cfg)
    check("small block is one step", normal.stageCount == 1)
    check("oversized block is staged", big.stageCount == 3)
    p.enqueue([normal, big])
    var steps: [RichTextWarmupPolicy.Step] = []
    var now = 0.0
    while !p.isEmpty {
        p.beginSlice(at: now)
        while let step = p.nextStep(at: now) { steps.append(step); now += 1 }
        now += 1
    }
    let bigSteps = steps.filter { $0.entryID == "big" }
    check("oversized block runs normalize -> parse -> render in order",
          bigSteps.map(\.stageIndex) == [0, 1, 2] && bigSteps.allSatisfy { $0.stageCount == 3 })
    check("oversized chunk bytes stay bounded", bigSteps.allSatisfy { $0.stepUTF8Bytes == 8 * 1024 })
    check("small block after big in same phase completes last", steps.last?.entryID == "big" && p.completedBlocks == 2)
}

// 6. Pause/resume per hot-state reason; cancel clears and bumps epoch.
do {
    var p = RichTextWarmupPolicy()
    p.enqueue([.init(id: "a", phase: .visible, utf8Bytes: 10)])
    let epoch0 = p.epoch
    p.pause(.scroll)
    p.pause(.keyboard)
    p.pause(.largeTextMode)
    p.beginSlice(at: 0)
    check("paused hot states yield no work", p.nextStep(at: 0) == nil && p.isPaused)
    p.resume(.scroll)
    check("still paused while keyboard/large-text remain", p.nextStep(at: 0) == nil)
    p.resume(.keyboard)
    p.resume(.largeTextMode)
    check("resume after all hot states clears restores work", p.nextStep(at: 0) == .init(entryID: "a", phase: .visible, stageIndex: 0, stageCount: 1, stepUTF8Bytes: 10))
    p.enqueue([.init(id: "b", phase: .idle, utf8Bytes: 10)])
    p.cancel()
    check("cancel clears queue, marks cancelled and bumps epoch",
          p.isEmpty && p.isCancelled && p.epoch == epoch0 + 1 && p.nextStep(at: 1) == nil)
}

// 7. Cache key contains content version, width, font size, theme, render version.
do {
    let base = RichTextRenderKey.make(for: "中文 **markdown**", width: 370, fontSize: 16.5, theme: "light")
    let same = RichTextRenderKey.make(for: "中文 **markdown**", width: 370.4, fontSize: 16.5, theme: "light")
    check("same inputs produce the same key (rounded width)", base == same)
    check("content version changes key", base != RichTextRenderKey.make(for: "中文 **markdown**!", width: 370, fontSize: 16.5, theme: "light"))
    check("width/rotation changes key", base != RichTextRenderKey.make(for: "中文 **markdown**", width: 844, fontSize: 16.5, theme: "light"))
    check("font size changes key", base != RichTextRenderKey.make(for: "中文 **markdown**", width: 370, fontSize: 21, theme: "light"))
    check("theme changes key", base != RichTextRenderKey.make(for: "中文 **markdown**", width: 370, fontSize: 16.5, theme: "dark"))
    check("render version changes key", base != RichTextRenderKey.make(for: "中文 **markdown**", width: 370, fontSize: 16.5, theme: "light", renderVersion: RichTextRenderKey.currentRenderVersion + 1))
    check("content version is deterministic UTF-8 FNV-1a",
          RichTextRenderKey.contentVersion(of: "中a😀") == RichTextRenderKey.contentVersion(of: "中a😀")
          && RichTextRenderKey.contentVersion(of: "中a😀") != RichTextRenderKey.contentVersion(of: "中a😁"))
}

print(failures == 0 ? "ALL PASSED" : "FAILED \(failures)")
exit(failures == 0 ? 0 : 1)
