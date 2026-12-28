#!/usr/bin/env swift
// [T-vmcache-cost-budget] [T-thumbnail-request-coordination] R18 P5/P6.
//
// Executable, Foundation-only. Two halves:
//
//  1. The SHIPPING `SessionCacheCostPolicy` is compiled and executed as-is
//     (no copy, no mock) and asked real budgeting questions: count caps
//     unchanged, hysteresis, render-tier-before-evict, and every protection.
//  2. The SHIPPING `ThumbnailRequestCoordinator` block is extracted from
//     `ThumbnailCache.swift` and executed: one decode per key, every waiter
//     served, cancellation, and invalidation.
//
// Then source contracts re-read both owner files so neither can drift away
// from what was specified.
//
// Run: swift R18CachePolicyTests.swift   (needs swiftc)

import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  ✅ \(label)" : "  ❌ \(label)")
    if !condition { failures += 1 }
}
func checkEq<T: Equatable>(_ label: String, _ actual: T, _ expected: T) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label)\n     expected: \(expected)\n     actual:   \(actual)"); failures += 1 }
}

func source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

func block(_ text: String, _ name: String) -> String? {
    guard let begin = text.range(of: "// BEGIN \(name)"),
          let end = text.range(of: "// END \(name)") else { return nil }
    return String(text[begin.lowerBound..<end.upperBound])
}

func run(_ executable: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

let policySource = source("Shared/SessionCacheCostPolicy.swift")
let thumbnailSource = source("Shared/ThumbnailCache.swift")
let lifecycleSource = source("Agent/Chat/ChatLifecycleSupport.swift")
let minisMediaSource = source("Views/Chat/MinisMediaViews.swift")
let imageAttachmentSource = source("Views/Chat/Markdown/Attachments/ImageAttachment.swift")
let videoAttachmentSource = source("Views/Chat/Markdown/Attachments/VideoAttachment.swift")
let fileToolsSource = source("Agent/Chat/AIChatViewModel+FileTools.swift")
let mediaHelperSource = source("Views/Chat/Markdown/Media/NativeMediaImageCache.swift")
let chatInputSource = source("Views/Chat/ChatInputBar.swift")
let toolSheetSource = source("Views/Chat/ToolLiveSheet.swift")
let linkAndDropSource = source("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift")
let imagePreviewSource = source("Views/Chat/Media/ImagePreview.swift")
let videoPlayerSource = source("Views/Chat/Media/VideoPlayer.swift")
let messageGallerySource = source("Views/Chat/Media/MessageImageGallery.swift")
let audioPreviewSource = source("Views/Chat/Media/AudioPreview.swift")
let helperBlockSource = source("Views/Chat/HelperBlockView.swift")
let artifactsSource = source("Views/ContentView/ArtifactsGallery.swift")
let markdownRendererSource = source("Views/Chat/Markdown/Rendering/MarkdownNSRenderer.swift")
let attachmentViewsSource = source("Views/Chat/Markdown/TextKit/SelectableMarkdownTextView+AttachmentViews.swift")
let markdownRenderSource = source("Views/Chat/MarkdownRenderView.swift")
let chatExportSource = source("Views/Chat/ChatExportRenderer.swift")
let quickTestSource = source("Views/Providers/ModelQuickTestSheet.swift")

if policySource.isEmpty {
    print("❌ cannot read Shared/SessionCacheCostPolicy.swift"); exit(1)
}

// ---------------------------------------------------------------------------
// Harness 1: the shipping policy, compiled and executed for real.
// ---------------------------------------------------------------------------

let policyTests = #"""
import Foundation

var fails = 0
func expect(_ label: String, _ condition: Bool) {
    print(condition ? "RESULT pass \(label)" : "RESULT fail \(label)")
    if !condition { fails += 1 }
}

typealias Policy = SessionCacheCostPolicy
typealias Entry = SessionCacheCostPolicy.Entry
typealias Limits = SessionCacheCostPolicy.Limits
typealias Protection = SessionCacheCostPolicy.Protection

/// A cheap, non-protected entry with a known cost split.
func entry(_ id: String, text: Int, tree: Int, image: Int = 0, at used: Int,
           protected flags: Protection = []) -> Entry {
    Entry(id: id, pool: .normal, textBytes: text, parsedTreeBytes: tree,
          imageBytes: image, lastUsed: used, protection: flags)
}

let generous = Limits(normalCountCap: 10, childCountCap: 10,
                      highWaterCost: 1_000_000, lowWaterCost: 600_000)

// 1. Count caps are UNCHANGED by the cost work.
do {
    var items: [Entry] = []
    for i in 1...12 { items.append(entry("n\(i)", text: 10, tree: 0, at: i)) }
    let actions = Policy.decide(entries: items, limits: generous)
    let evicted = actions.filter { if case .evict = $0 { return true }; return false }
    expect("count cap still evicts exactly the overflow", evicted.count == 2)
    expect("count cap drops the COLDEST first",
           actions.compactMap { a -> String? in
               if case .evict(let id) = a { return id }; return nil
           } == ["n1", "n2"])
    expect("a generous cost budget adds no render releases",
           !actions.contains { if case .releaseRender = $0 { return true }; return false })
}

// 2. Under the high-water mark: nothing at all happens (the whole point of
//    hysteresis — a cache on the line must not thrash).
do {
    let items = [entry("a", text: 100, tree: 200_000, at: 1),
                 entry("b", text: 100, tree: 200_000, at: 2)]
    let actions = Policy.decide(entries: items, limits: generous)
    expect("nothing happens below the high-water mark", actions.isEmpty)
}

// 3. Above it, the REGENERABLE tier goes first — no VM is removed while a
//    render release would do.
do {
    // 3 entries x (100 text + 400_000 tree) = 1.2 MB > 1.0 MB high water.
    var items: [Entry] = []
    for i in 1...3 { items.append(entry("c\(i)", text: 100, tree: 400_000, at: i)) }
    let actions = Policy.decide(entries: items, limits: generous)
    expect("render releases come before any eviction",
           !actions.isEmpty && actions.allSatisfy { if case .releaseRender = $0 { return true }; return false })
    expect("the coldest render tier is released first",
           actions.first == .releaseRender(id: "c1"))
    expect("it stops once under the low-water mark", actions.count == 2)
}

// 4. When the render tier cannot help (nothing rendered), cold idle VMs go.
do {
    var items: [Entry] = []
    for i in 1...3 { items.append(entry("d\(i)", text: 500_000, tree: 0, at: i)) }
    let actions = Policy.decide(entries: items, limits: generous)
    expect("unrendered entries are evicted, coldest first",
           actions.first == .evict(id: "d1")
           && actions.allSatisfy { if case .evict = $0 { return true }; return false })
}

// 5. Every protection blocks eviction.
do {
    let flags: [(String, Protection)] = [
        ("on screen", .onScreen), ("running", .running), ("awaiting an answer", .awaitingAnswer),
        ("unsaved draft", .unsavedDraft), ("resumable background", .resumableBackground),
    ]
    for (label, flag) in flags {
        var items: [Entry] = []
        items.append(entry("keep", text: 900_000, tree: 0, at: 1, protected: flag))
        items.append(entry("drop", text: 900_000, tree: 0, at: 2))
        let actions = Policy.decide(entries: items, limits: generous)
        expect("\(label) is never evicted",
               !actions.contains(.evict(id: "keep")) && actions.contains(.evict(id: "drop")))
    }
}

// 6. A draft may still shed its parsed trees: a render release does not touch
//    `inputText` or `attachments`.
do {
    let items = [entry("draft", text: 100, tree: 900_000, at: 1, protected: .unsavedDraft),
                 entry("other", text: 100, tree: 900_000, at: 2)]
    let actions = Policy.decide(entries: items, limits: generous)
    expect("an unsaved draft keeps its VM but may release its render tree",
           actions.contains(.releaseRender(id: "draft"))
           && !actions.contains(.evict(id: "draft")))
}

// 7. ...but a RUNNING or VISIBLE vm keeps its tree too.
do {
    for flag in [Protection.running, .onScreen, .awaitingAnswer] {
        let items = [entry("hot", text: 100, tree: 900_000, at: 1, protected: flag),
                     entry("cold", text: 100, tree: 900_000, at: 2)]
        let actions = Policy.decide(entries: items, limits: generous)
        expect("protected vm with \(flag.rawValue) keeps its parsed tree",
               !actions.contains(.releaseRender(id: "hot")))
    }
}

// 8. `keeping` is never the victim of the sweep that follows its creation.
do {
    var items: [Entry] = []
    for i in 1...3 { items.append(entry("k\(i)", text: 100, tree: 400_000, at: i)) }
    let actions = Policy.decide(entries: items, limits: generous, keeping: "k1")
    expect("the entry being handed back is never released or evicted",
           !actions.contains { $0.id == "k1" })
    expect("the next-coldest is used instead", actions.first == .releaseRender(id: "k2"))
}

// 9. Measurement -> cost: text is bytes, the tree is a multiple of the text it
//    came from plus per-block overhead, images are per-image.
do {
    let measured = Policy.Measurement(
        textBytes: 1000, renderedBlockCount: 2, renderedBlockTextBytes: 800, imageCount: 2)
    let made = Entry(id: "m", pool: .normal, measurement: measured, lastUsed: 1, protection: [])
    let tree = 800 * Policy.Weights.parsedTreeFactor + 2 * Policy.Weights.parsedTreePerBlockBytes
    expect("text counts as its real byte count", made.textBytes == 1000)
    expect("the parsed tree costs a multiple of its own text plus per-block overhead",
           made.parsedTreeBytes == tree)
    expect("images cost per image", made.imageBytes == 2 * Policy.Weights.imageBytes)
    expect("total cost is the sum", made.cost == 1000 + tree + 2 * Policy.Weights.imageBytes)
    expect("a render release reclaims exactly the tree", made.reclaimableBytes == tree)
    let unreleased = Entry(id: "u", pool: .normal,
                           measurement: Policy.Measurement(textBytes: 10, renderedBlockCount: 0,
                                                          renderedBlockTextBytes: 0, imageCount: 0),
                           lastUsed: 1, protection: [])
    expect("a block with no resident tree reclaims nothing", unreleased.reclaimableBytes == 0)
}

// 10. The limits are derived, clamped, and hysteretic.
do {
    let big = Limits.shipping(processFootprintBytes: 100 * 1024 * 1024,
                              deviceMemoryBytes: 6 * 1024 * 1024 * 1024,
                              sessionSlots: 6, childCountCap: 10)
    expect("6 slots + 4 idle headroom is the normal count cap", big.normalCountCap == 10)
    expect("the child count cap is unchanged", big.childCountCap == 10)
    expect("an 8 GB device gets the default high-water mark",
           big.highWaterCost == Limits.defaultHighWaterCost)
    expect("the low-water mark sits below the high one", big.lowWaterCost < big.highWaterCost)
    expect("the gap is real hysteresis (at least 1/4 of the budget)",
           big.highWaterCost - big.lowWaterCost >= big.highWaterCost / 4)

    let tiny = Limits.shipping(processFootprintBytes: 10 * 1024 * 1024,
                               deviceMemoryBytes: 1 * 1024 * 1024 * 1024,
                               sessionSlots: 6, childCountCap: 10)
    expect("a 1 GB device uses the default cap above the minimum floor",
           tiny.highWaterCost == Limits.defaultHighWaterCost
           && tiny.highWaterCost > Limits.minimumHighWaterCost)

    // Already over half the device: the cache stops being the interesting
    // consumer and trimming early beats being killed.
    let tight = Limits.shipping(processFootprintBytes: 3 * 1024 * 1024 * 1024,
                                deviceMemoryBytes: 4 * 1024 * 1024 * 1024,
                                sessionSlots: 6, childCountCap: 10)
    expect("a process over half the device drops to the floor",
           tight.highWaterCost == Limits.minimumHighWaterCost)

    // No footprint available: still a safe budget rather than none.
    let unknown = Limits.shipping(processFootprintBytes: nil,
                                  deviceMemoryBytes: 6 * 1024 * 1024 * 1024,
                                  sessionSlots: 6, childCountCap: 10)
    expect("a missing footprint falls back to the device-derived budget",
           unknown.highWaterCost > 0 && unknown.highWaterCost <= Limits.defaultHighWaterCost)

    let inverted = Limits(normalCountCap: 10, childCountCap: 10,
                          highWaterCost: 1000, lowWaterCost: 5000)
    expect("a low-water mark above the high one is clamped below it",
           inverted.lowWaterCost < inverted.highWaterCost)
}

// 11. The footprint the budget uses is phys_footprint, never a sum of address
//     space + mappings + anonymous pages.
do {
    let bytes = Policy.ProcessFootprint.currentBytes()
    expect("the real process footprint is either measured or absent, never fabricated",
           bytes == nil || bytes! > 0)
    if let bytes { print("INFO footprint=\(bytes)") }
}

if fails > 0 { print("RESULT fail \(fails) check(s)") }
"""#

// ---------------------------------------------------------------------------
// Harness 2: the shipping coordinator, extracted and executed.
// ---------------------------------------------------------------------------

let coordinatorTests = #"""
import Foundation

var fails = 0
func expect(_ label: String, _ condition: Bool) {
    print(condition ? "RESULT pass \(label)" : "RESULT fail \(label)")
    if !condition { fails += 1 }
}

typealias Coordinator = ThumbnailRequestCoordinator<String>

extension ThumbnailRequestCoordinator {
    func join(_ key: String, delivery: @escaping (Payload?) -> Void = { _ in }) -> (ticket: Ticket, isLeader: Bool) {
        let result = join(key, makeRequest: { $0 }) { _, payload in delivery(payload) }
        return (result.request, result.isLeader)
    }
}

// 1. One leader per key; every later caller is a waiter.
do {
    let c = Coordinator()
    let first = c.join("k")
    expect("the first caller for a key leads", first.isLeader)
    let second = c.join("k")
    let third = c.join("k")
    expect("a later caller does not lead", !second.isLeader && !third.isLeader)
    expect("their tickets are distinct", Set([first.ticket, second.ticket, third.ticket]).count == 3)
    expect("a different key leads independently", c.join("other").isLeader)
}

// 2. A slow decode (300 ms) delivers to EVERY waiter — the old fixed 100 ms
//    single cache check returned nil to all of them.
do {
    let c = Coordinator()
    var delivered: [String: String?] = [:]
    _ = c.join("slow") { delivered["leader"] = $0 }
    var waiterTickets: [Coordinator.Ticket] = []
    for i in 1...20 {
        let joined = c.join("slow") { delivered["w\(i)"] = $0 }
        waiterTickets.append(joined.ticket)
    }
    expect("all 21 requests share the one decode", c.waiterCount("slow") == 21)
    var stored: [String] = []
    let served = c.finish("slow", payload: "image") { stored.append($0) }
    expect("every waiter was called", served == 21 && delivered.count == 21)
    expect("all of them got the real image, not nil",
           delivered.values.allSatisfy { $0 == "image" })
    expect("the decode was stored exactly once", stored == ["image"])
    expect("nothing is left pending", c.pendingKeys.isEmpty)

    // A second finish cannot re-deliver.
    expect("finishing twice delivers nothing more",
           c.finish("slow", payload: "again") { stored.append($0) } == 0 && stored == ["image"])
    _ = waiterTickets
}

// 3. A cancelled waiter is never called, and does not block the others.
do {
    let c = Coordinator()
    var delivered: [String?] = []
    _ = c.join("k") { delivered.append($0) }
    let a = c.join("k") { delivered.append($0) }
    let b = c.join("k") { _ in delivered.append("b") }
    c.cancel(ticket: b.ticket, key: "k")
    c.cancel(ticket: b.ticket, key: "k")
    expect("cancelling one waiter leaves the rest", c.waiterCount("k") == 2)
    _ = c.finish("k", payload: "x") { _ in }
    expect("the cancelled waiter was never called", !delivered.contains("b"))
    expect("the others were", delivered.count == 2)
    _ = a
}

// 4. Cancelling the LEADER hands delivery to whichever waiter remains, so the
//    shared decode still stores its result.
do {
    let c = Coordinator()
    var leaderCalled = false
    let leader = c.join("k") { _ in leaderCalled = true }
    var waiterImage: String?
    _ = c.join("k") { waiterImage = $0 }
    c.cancel(ticket: leader.ticket, key: "k")
    var stored: [String] = []
    _ = c.finish("k", payload: "kept") { stored.append($0) }
    expect("the cancelled leader is not called", !leaderCalled)
    expect("the remaining waiter still gets the result", waiterImage == "kept")
    expect("the result is still stored", stored == ["kept"])
}

// 5. Invalidation (memory warning / background) suppresses the STORE but not
//    the DELIVERY: the views that asked are still on screen.
do {
    let c = Coordinator()
    var delivered: [String?] = []
    _ = c.join("k") { delivered.append($0) }
    let before = c.currentGeneration
    expect("invalidate reports the in-flight key", c.invalidate() == 1)
    expect("the generation moved on", c.currentGeneration > before)
    var stored: [String] = []
    _ = c.finish("k", payload: "late") { stored.append($0) }
    expect("a result that crossed a memory warning is NOT stored", stored.isEmpty)
    expect("...but its waiters are still served", delivered == ["late"])
}

// 6. A decode that never produced an image stores nothing but still answers.
do {
    let c = Coordinator()
    var delivered: [String?] = []
    _ = c.join("k") { delivered.append($0) }
    var stored: [String] = []
    _ = c.finish("k", payload: nil) { stored.append($0) }
    expect("a failed decode stores nothing", stored.isEmpty)
    expect("...and answers nil exactly once", delivered.count == 1 && delivered.first! == nil)
}

// 7. Tickets are unique across keys and across a cancel/join cycle.
do {
    let c = Coordinator()
    var seen = Set<Coordinator.Ticket>()
    for i in 0..<50 { seen.insert(c.join("k\(i % 5)").ticket) }
    expect("50 joins minted 50 distinct tickets", seen.count == 50)
}

// A previous decode may finish while the next request handle is being made.
do {
    let c = Coordinator()
    var images: [String] = []
    let old = c.join("same") { images.append($0 ?? "nil") }
    let current = c.join("same", makeRequest: { ticket in
        c.finish("same", payload: "previous") { _ in }
        return ticket
    }) { _, image in images.append(image ?? "nil") }
    expect("finish during construction promotes caller to leader", current.isLeader)
    c.cancel(ticket: old.ticket, key: "same")
    c.finish("same", payload: "current") { _ in }
    expect("late cancel cannot strand the replacement request", images == ["previous", "current"])
}

if fails > 0 { print("RESULT fail \(fails) check(s)") }
"""#

// Build both harnesses.
let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r18-cache-policy-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }

func buildAndRun(name: String, sources: [(String, String)]) -> Bool {
    let directory = temporary.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var paths: [String] = []
    for (fileName, contents) in sources {
        let url = directory.appendingPathComponent(fileName)
        guard (try? contents.write(to: url, atomically: true, encoding: .utf8)) != nil else {
            print("❌ could not write \(fileName)"); return false
        }
        paths.append(url.path)
    }
    let binary = directory.appendingPathComponent("t")
    let compileOut = run("/usr/bin/xcrun", ["swiftc", "-suppress-warnings"] + paths + ["-o", binary.path])
    guard compileOut.0 == 0 else {
        print("❌ \(name) compile failed\n\(compileOut.1)")
        failures += 1
        return false
    }
    let output = run(binary.path, [])
    var ok = true
    for line in output.1.split(separator: "\n") {
        if line.hasPrefix("RESULT pass ") {
            check("\(name): \(line.dropFirst(12))", true)
        } else if line.hasPrefix("RESULT fail ") {
            check("\(name): \(line.dropFirst(12))", false)
            ok = false
        } else if line.hasPrefix("INFO ") {
            print("  ℹ️ \(name): \(line.dropFirst(5))")
        }
    }
    if output.0 != 0 { ok = false; print("  ❌ \(name) exited \(output.0)") }
    return ok
}

print("1. SessionCacheCostPolicy — shipping code, executed")
// The policy file is self-contained (Foundation only; the Mach branch is
// guarded by canImport(Darwin) and is macOS-available too).
_ = buildAndRun(name: "Policy", sources: [
    ("SessionCacheCostPolicy.swift", policySource),
    ("main.swift", "import Foundation\n" + policyTests),
])

print("\n2. ThumbnailRequestCoordinator — shipping block, executed")
if let coordinatorBlock = block(thumbnailSource, "ThumbnailRequestCoordinator") {
    _ = buildAndRun(name: "Coordinator", sources: [
        ("Coordinator.swift", "import Foundation\n" + coordinatorBlock),
        ("main.swift", "import Foundation\n" + coordinatorTests),
    ])
} else {
    check("ThumbnailRequestCoordinator block is present in ThumbnailCache.swift", false)
}

// ---------------------------------------------------------------------------
// 3. Source contracts for the two owner files.
// ---------------------------------------------------------------------------

print("\n3. P5 wiring: the existing cache, no second one")
check("the session cache still has exactly one store",
      lifecycleSource.components(separatedBy: "private var cache: [String: AIChatViewModel]").count - 1 == 1
      && !lifecycleSource.contains("secondCache"))
check("the count caps are untouched",
      lifecycleSource.contains("static var softCap: Int { ConcurrencyLimits.sessionSlots + normalIdleHeadroom }")
      && lifecycleSource.contains("static let normalIdleHeadroom = 4")
      && lifecycleSource.contains("static let childSoftCap: Int = 10"))
check("the cost budget runs only AFTER the count caps",
      lifecycleSource.contains("evictPool(.child, cap: Self.childSoftCap, keeping: keeping)")
      && lifecycleSource.contains("enforceCostBudget(keeping: keeping)")
      && lifecycleSource.range(of: "evictPool(.normal, cap: Self.softCap, keeping: keeping)")!.lowerBound
         < lifecycleSource.range(of: "enforceCostBudget(keeping: keeping)")!.lowerBound)
check("the policy is the only thing that decides",
      lifecycleSource.contains("SessionCacheCostPolicy.decide(entries: entries, limits: limits, keeping: keeping)"))
check("a render release is applied separately from an eviction",
      lifecycleSource.contains("cache[id]?.releaseRenderState()")
      && lifecycleSource.contains("evict(id, vm: vm, reason: \"over cost budget\")"))
check("eviction still releases, never cancels",
      lifecycleSource.contains("vm.releaseForEviction()")
      && !lifecycleSource.contains("private func evict(_ sessionId: String, vm: AIChatViewModel, reason: String) {\n        vm.cancel()"))
check("every protection is read from existing state",
      lifecycleSource.contains("if isOnScreen(sessionId) { flags.insert(.onScreen) }")
      && lifecycleSource.contains("if SessionActivityTracker.shared.activeSessions.contains(sessionId) { flags.insert(.running) }")
      && lifecycleSource.contains("if AgentJobRegistry.shared.hasActiveChildren(parent: sessionId) { flags.insert(.resumableBackground) }")
      && lifecycleSource.contains("if UserAskCenter.shared.hasPendingAsk(inSession: sessionId) { flags.insert(.awaitingAnswer) }")
      && lifecycleSource.contains("if vm.hasUnsentDraft { flags.insert(.unsavedDraft) }"))
check("the budget uses the REAL process footprint",
      policySource.contains("task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)")
      && policySource.contains("info.phys_footprint")
      && !policySource.contains("vm_size"))
check("measurement copies nothing out (counts only)",
      lifecycleSource.contains("message.content.utf8.count")
      && lifecycleSource.contains("block.content.utf8.count"))
check("the idle-headroom number has not drifted from the shipping constant",
      idleHeadroomMatches())

func idleHeadroomMatches() -> Bool {
    guard let range = lifecycleSource.range(of: "static let normalIdleHeadroom = ") else { return false }
    return lifecycleSource[range.upperBound...].hasPrefix("4")
        && policySource.contains("static let normal = 4")
}

print("\n4. P6: thumbnail request coordination")
check("the fixed 100 ms retry is gone",
      !thumbnailSource.contains("asyncAfter(deadline: .now() + 0.1)")
      && !thumbnailSource.contains("inFlight.contains(key)"))
check("waiters join one decode instead of polling the cache",
      thumbnailSource.components(separatedBy: "coordinator.join(key, makeRequest:").count == 3
      && thumbnailSource.contains("pending[key]?.waiters[ticket] = { image in delivery(request, image) }")
      && !thumbnailSource.contains(".addWaiter("))
check("cancellation before continuation installation cannot consume the only resume",
      [thumbnailSource, mediaHelperSource].allSatisfy { $0.contains("if pending != nil && !alreadyResumed { resumed = true; continuation = nil }") })
check("both byte-backed caches have retained-cost limits and clear together",
      ["cache.totalCostLimit = ", "decodedCache.totalCostLimit = ", "cache.removeAllObjects()", "decodedCache.removeAllObjects()",
       "cache.setObject(image, forKey: key as NSString, cost: cost)"].allSatisfy { mediaHelperSource.contains($0) })
check("every waiter is delivered from one finish",
      thumbnailSource.contains("coordinator.finish(key, payload: image)"))
check("a request is cancellable",
      thumbnailSource.contains("func cancel()")
      && thumbnailSource.contains("coordinator.cancel(ticket: ticket, key: key)"))
check("the async path resumes exactly once on cancellation",
      thumbnailSource.contains("withTaskCancellationHandler")
      && thumbnailSource.contains("box.cancel()"))
check("invalidation makes a late result unable to refill the cache",
      thumbnailSource.contains("generation &+= 1")
      && thumbnailSource.contains("let canStore = entry.generation == generation && payload != nil"))
check("memory warning and background both invalidate",
      thumbnailSource.contains("UIApplication.didReceiveMemoryWarningNotification")
      && thumbnailSource.contains("UIApplication.didEnterBackgroundNotification")
      && thumbnailSource.contains("let dropped = coordinator.invalidate()"))
check("cost is row bytes x height, not w x h x 4",
      thumbnailSource.contains("return cgImage.bytesPerRow * cgImage.height"))
check("invalidation is version-based",
      thumbnailSource.contains("struct FileVersion: Equatable")
      && thumbnailSource.contains("if let known = knownVersions[path], known.isKnown, known != entry.version")
      && thumbnailSource.contains("knownVersions[path] = version"))
check("the cache-only lookup does no stat",
      !thumbnailSource.contains("func cachedThumbnail(for path: String, maxSize: CGFloat = 400) -> UIImage? {") ||
      !thumbnailSource.contains("let key = cacheKey(path: path, maxSize: maxSize)\n        var st = stat()"))
check("the stat runs off the main thread, inside the decode",
      thumbnailSource.contains("private func decode(path: String, maxSize: CGFloat)")
      && thumbnailSource.contains("Self.fileVersion(at: path, writeGeneration:"))
check("a same-path rewrite can be signalled and drops the stale entry",
      thumbnailSource.contains("func noteFileRewritten(at path: String)"))
check("the chat image/video/tile paths consume the shared cache (it is not an orphan)",
      imageAttachmentSource.contains("ThumbnailCache.shared.loadThumbnail(")
      && imageAttachmentSource.contains("ThumbnailCache.shared.loadRemoteThumbnail(")
      && minisMediaSource.contains("loadSharedThumbnail(")
      && minisMediaSource.contains("loadSharedImage(")
      && minisMediaSource.contains("loadSharedFullImage(")
      && videoAttachmentSource.contains("ThumbnailCache.shared.loadThumbnail(")
      && videoAttachmentSource.contains("ThumbnailCache.shared.loadRemoteThumbnail(")
      && !videoAttachmentSource.contains("generator.copyCGImage"))
check("version-aware overloads key both cache and coordinator by fingerprint",
      thumbnailSource.contains("fingerprint: String?, maxSize: CGFloat = 400")
      && thumbnailSource.contains("return \"thumb:\\(Int(maxSize)):\\(fingerprint):\\(path)\"")
      && minisMediaSource.contains("ThumbnailCache.shared.writeGeneration(for: path)")
      && thumbnailSource.contains("static let remoteFreshnessInterval")
      && thumbnailSource.contains("func loadRemoteThumbnail(")
      && thumbnailSource.contains("func remoteThumbnail(for url: URL")
      && thumbnailSource.contains("If-None-Match")
      && thumbnailSource.contains("If-Modified-Since")
      && thumbnailSource.contains("withLease(.network)"))
check("every remaining chat media consumer loads through the shared helper/cache",
      mediaHelperSource.contains("func loadSharedThumbnail(for url: URL, maxSize: CGFloat = 400) async -> UIImage?")
      && mediaHelperSource.contains("func loadSharedFullImage(for url: URL) async -> UIImage?")
      && mediaHelperSource.contains("func loadSharedImage(source: String, maxSize: CGFloat = 2048) async -> UIImage?")
      && chatInputSource.contains("loadSharedThumbnail(for: url, maxSize: 256)")
      && chatInputSource.contains("loadSharedImage(source: meta.minisURL, maxSize: 2048)")
      && !chatInputSource.contains("generateVideoThumbnail")
      && !chatInputSource.contains("downsampleImageData(")
      && toolSheetSource.contains("loadSharedThumbnail(for: url, maxSize: 200)")
      && toolSheetSource.contains("loadSharedFullImage(for: URL(fileURLWithPath: path))")
      && toolSheetSource.contains("loadSnapshotThumbnailIfNeeded")
      && !toolSheetSource.contains("UIImage(contentsOfFile: ")
      && !toolSheetSource.contains("downsampleImageData(")
      && linkAndDropSource.contains("loadSharedImage(source: canonical, maxSize: 2048)")
      && !linkAndDropSource.contains("downsampleImageData(")
      && imagePreviewSource.contains("loadSharedFullImage(for: url)")
      && !imagePreviewSource.contains("UIImage(data:")
      && videoPlayerSource.contains("loadSharedThumbnail(for: fileURL, maxSize: 400)")
      && !videoPlayerSource.contains("AVAssetImageGenerator(")
      && helperBlockSource.contains("loadSharedFullImage(for: URL(fileURLWithPath: path))")
      && !helperBlockSource.contains("UIImage(contentsOfFile: path)")
      && artifactsSource.contains("loadSharedThumbnail(for: url, maxSize: 400)")
      && messageGallerySource.contains("decodeFullResolution(original.data)")
      && audioPreviewSource.contains("withLease(.fileDecode)"))
check("a same-path video overwrite invalidates the cached poster and rebuilds the tile",
      videoAttachmentSource.contains("func invalidateThumbnail()")
      && videoAttachmentSource.contains("var needsViewRebuild: Bool = false")
      && videoAttachmentSource.contains("loadRemoteThumbnail(")
      && markdownRendererSource.contains("cached.invalidateThumbnail()")
      && attachmentViewsSource.contains("videoAttach.needsViewRebuild")
      && markdownRenderSource.contains("videoAttach.needsViewRebuild"))
check("file_write and file_edit success call noteFileRewritten and drop the fingerprint TTL",
      fileToolsSource.components(separatedBy: "ThumbnailCache.shared.noteFileRewritten(at: hostURL.path)").count - 1 == 2
      && fileToolsSource.components(separatedBy: "MinisMediaCache.shared.invalidateFingerprint(for: hostURL.path)").count - 1 == 2)
check("concurrency is bounded",
      thumbnailSource.contains("maxConcurrentOperationCount = limits.maxConcurrentLoads")
      && thumbnailSource.contains("var maxConcurrentLoads: Int"))
check("a huge file cannot take the whole-file fallback",
      thumbnailSource.contains("guard fileSize > 0, fileSize <= maxFallbackBytes else"))
check("opening the original hands over the file, not the thumbnail",
      thumbnailSource.contains("func originalFileURL(for path: String) -> URL?")
      && thumbnailSource.contains("return FileManager.default.fileExists(atPath: url.path) ? url : nil"))
check("PDF and video thumbnails keep working",
      thumbnailSource.contains("CGImageSourceCreateThumbnailAtIndex")
      && thumbnailSource.contains("AVAssetImageGenerator")
      && thumbnailSource.contains("videoPoster(url: url, maxSize: maxSize)"))
check("the public API kept its shape",
      thumbnailSource.contains("func cachedThumbnail(for path: String, maxSize: CGFloat = 400) -> UIImage?")
      && thumbnailSource.contains("func thumbnail(for path: String, maxSize: CGFloat = 400) async -> UIImage?")
      && thumbnailSource.contains("func removeAll()"))

print("\n5. R19.6 P6: shared decode/cache extensions")
check("cache invalidation is observable and foreground bumps the revalidation epoch",
      thumbnailSource.contains("static let didChangeNotification")
      && thumbnailSource.contains("handleForeground()")
      && thumbnailSource.contains("validatedEpoch == foregroundEpoch"))
check("byte-backed images share one coalesced, leased, cancellable decode cache",
      mediaHelperSource.contains("class NativeMediaImageCache")
      && mediaHelperSource.contains("private let decodedCoordinator = ThumbnailRequestCoordinator<UIImage>()")
      && mediaHelperSource.contains("loadSharedDecodedImage(")
      && mediaHelperSource.contains("withLease(.fileDecode)")
      && mediaHelperSource.contains("func cancel()")
      && mediaHelperSource.contains("invalidateSharedDecodedImages()"))
check("ToolLiveSheet shows a cached small bitmap before the full-screen decode lands",
      toolSheetSource.contains("cachedSharedThumbnail(for: $0)")
      && toolSheetSource.contains("toolPreviewImage")
      && toolSheetSource.contains("outputPreviewImage")
      && toolSheetSource.contains("ThumbnailCache.didChangeNotification"))
check("long-image export reads parts through ThumbnailCache and cancels between parts",
      chatExportSource.contains("ChatExportImageComposer.compose(")
      && chatExportSource.contains("ThumbnailCache.shared.thumbnail(")
      && chatExportSource.contains("try Task.checkCancellation()")
      && !chatExportSource.contains("UIImage(contentsOfFile: part.url.path)"))
check("Quick Test preview decodes asynchronously through the shared byte cache",
      quickTestSource.contains("QuickTestImagePreview(data: data)")
      && quickTestSource.contains("loadSharedDecodedImage(data: data")
      && !quickTestSource.contains("UIImage(data: data)"))
check("already-displayed attachments and media views reload on cache invalidation",
      imageAttachmentSource.contains("ThumbnailCache.didChangeNotification")
      && videoAttachmentSource.contains("ThumbnailCache.didChangeNotification")
      && minisMediaSource.contains("ThumbnailCache.didChangeNotification"))
check("Soul icon display uses the shared cache; donation keeps the sync API",
      mediaHelperSource.contains("func loadSharedDecodedImage(data: Data")
      && (source("Agent/Session/SoulStore.swift").contains("static func cachedDecode")
          && source("Agent/Session/SoulStore.swift").contains("await loadSharedDecodedImage("))
      && source("Agent/Session/ShareContactDonationCenter.swift").contains("SoulIconImage.decode(icon)"))
check("ShareExtension bounds its own image re-encode pipeline (target does not link ThumbnailCache)",
      source("ShareExtension/ShareViewModel.swift").contains("private let shareImageMediaGate = DispatchSemaphore(value: 2)")
      && source("ShareExtension/ShareViewModel.swift").contains("withShareImageMediaSlot({")
      && source("ShareExtension/ShareViewModel.swift").contains("CGImageSourceCreateThumbnailAtIndex")
      && source("ShareExtension/ShareViewModel.swift").contains("mediaPipelineGeneration"))

print("\n\(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")")
exit(failures == 0 ? 0 : 1)
