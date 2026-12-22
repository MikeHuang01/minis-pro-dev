import Foundation

// P3 (R18): explicit budget for the tail rich-text warmup.
//
// This file is Foundation-only on purpose: the shipping policy is compiled by
// `R18RichTextWarmupPolicyTests` outside Xcode as well as into the app. It
// schedules *data preparation only* (plain text / Markdown cache / attributed
// cache). It never asks UIKit to lay out or pre-size an off-screen cell, so the
// old `isPrefetchingEnabled = false` contract and the coarse height estimate in
// `MessageListLayout.estimateTextBlockHeight` stay untouched.

/// Stable identity of a rendered rich-text block. The warmup coordinator uses
/// it to decide whether a block still needs its cache prepared after a content,
/// width, font, theme or renderer-version change.
struct RichTextRenderKey: Hashable, Sendable {
    let contentVersion: UInt64
    let width: Int
    let fontSizeTenths: Int
    let theme: String
    let renderVersion: Int

    /// Bump when the Markdown renderer output semantics change.
    static let currentRenderVersion = 1

    init(contentVersion: UInt64, width: Double, fontSize: Double, theme: String,
         renderVersion: Int = RichTextRenderKey.currentRenderVersion) {
        self.contentVersion = contentVersion
        self.width = Int(width.rounded())
        self.fontSizeTenths = Int((fontSize * 10).rounded())
        self.theme = theme
        self.renderVersion = renderVersion
    }

    /// Deterministic 64-bit FNV-1a content version. Swift's `Hasher` is seeded
    /// per process, so it is unsuitable for a cache key that must stay stable
    /// across launches.
    static func contentVersion(of text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    static func make(for text: String, width: Double, fontSize: Double, theme: String,
                     renderVersion: Int = RichTextRenderKey.currentRenderVersion) -> RichTextRenderKey {
        RichTextRenderKey(contentVersion: contentVersion(of: text), width: width,
                          fontSize: fontSize, theme: theme, renderVersion: renderVersion)
    }
}

/// Tunable per-slice budget. Defaults are the R16/R18 initial values: 2 ms of
/// frame work, at most 8 completed blocks and 32 KiB of source text per slice.
struct RichTextWarmupConfiguration: Equatable, Sendable {
    var maxWorkMilliseconds: Double = 2.0
    var maxBlocksPerSlice: Int = 8
    var maxUTF8BytesPerSlice: Int = 32 * 1024
    var oversizedBlockUTF8Bytes: Int = 8 * 1024
    var stageCountForOversizedBlock: Int = 3

    static let `default` = RichTextWarmupConfiguration()
}

enum RichTextWarmupPhase: Int, CaseIterable, Hashable, Sendable {
    /// Blocks currently covered by the viewport (tail of the chat at load).
    case visible
    /// Blocks one screen / a few messages away from the viewport.
    case adjacent
    /// Remaining blocks of the 80-message tail.
    case idle
}

/// Pure, deterministic scheduler for tail warmup work.
///
/// Order is strict: every visible block is prepared before the first adjacent
/// block, and every adjacent block before the first idle block. Each block is
/// one or more steps; an oversized block is split into `stageCount` separate
/// preparation steps so the coordinator can yield between them. Within a slice
/// the caller receives work while the wall-clock, completed-block and byte
/// budgets allow it. The first step of a slice is always handed out even when a
/// single block is larger than the whole byte budget, so the queue progresses.
struct RichTextWarmupPolicy {
    enum SuspendReason: Hashable, Sendable {
        case scroll
        case interaction
        case keyboard
        case largeTextMode
        case offscreen
        case lowPower
    }

    struct Entry: Equatable, Sendable {
        let id: String
        let phase: RichTextWarmupPhase
        let utf8Bytes: Int
        let stageCount: Int

        init(id: String, phase: RichTextWarmupPhase, utf8Bytes: Int,
             configuration: RichTextWarmupConfiguration = .default) {
            self.id = id
            self.phase = phase
            self.utf8Bytes = max(0, utf8Bytes)
            let oversized = utf8Bytes > configuration.oversizedBlockUTF8Bytes
            self.stageCount = oversized ? max(1, configuration.stageCountForOversizedBlock) : 1
        }
    }

    struct Step: Equatable, Sendable {
        let entryID: String
        let phase: RichTextWarmupPhase
        let stageIndex: Int
        let stageCount: Int
        let stepUTF8Bytes: Int

        var isFinalStage: Bool { stageIndex + 1 >= stageCount }
    }

    private struct Pending {
        let entry: Entry
        var nextStage: Int
    }

    let configuration: RichTextWarmupConfiguration
    private var visible: [Pending] = []
    private var adjacent: [Pending] = []
    private var idle: [Pending] = []
    private var sliceStartedAt: TimeInterval?
    private var stepsInSlice = 0
    private var blocksInSlice = 0
    private var bytesInSlice = 0

    private(set) var suspensions: Set<SuspendReason> = []
    private(set) var isCancelled = false
    private(set) var epoch: UInt64 = 0
    private(set) var completedBlocks = 0
    private(set) var completedSteps = 0

    init(configuration: RichTextWarmupConfiguration = .default) {
        self.configuration = configuration
    }

    var isPaused: Bool { !suspensions.isEmpty }
    var isEmpty: Bool { visible.isEmpty && adjacent.isEmpty && idle.isEmpty }
    var pendingBlockCount: Int { visible.count + adjacent.count + idle.count }
    var pendingBytes: Int {
        (visible + adjacent + idle).reduce(0) { $0 + $1.entry.utf8Bytes }
    }

    func pendingCount(in phase: RichTextWarmupPhase) -> Int {
        switch phase {
        case .visible: return visible.count
        case .adjacent: return adjacent.count
        case .idle: return idle.count
        }
    }

    // MARK: Planning helpers

    /// Same tail rule as the old Phase 2b: 79/80 assistant messages are all in
    /// the tail; 81 messages drop exactly the oldest one (index 0).
    static func tailStartIndex(messageCount: Int, tailLimit: Int = 80) -> Int {
        max(0, min(messageCount, messageCount - max(0, tailLimit)))
    }

    static func tailRange(messageCount: Int, tailLimit: Int = 80) -> Range<Int> {
        let start = tailStartIndex(messageCount: messageCount, tailLimit: tailLimit)
        return start..<messageCount
    }

    // MARK: Enqueue / gates

    mutating func enqueue(_ entries: [Entry]) {
        for entry in entries {
            let pending = Pending(entry: entry, nextStage: 0)
            switch entry.phase {
            case .visible: visible.append(pending)
            case .adjacent: adjacent.append(pending)
            case .idle: idle.append(pending)
            }
        }
    }

    mutating func pause(_ reason: SuspendReason) {
        suspensions.insert(reason)
    }

    mutating func resume(_ reason: SuspendReason) {
        suspensions.remove(reason)
    }

    /// Cancels every pending item and invalidates in-flight generation.
    mutating func cancel() {
        visible.removeAll(keepingCapacity: false)
        adjacent.removeAll(keepingCapacity: false)
        idle.removeAll(keepingCapacity: false)
        suspensions.removeAll(keepingCapacity: false)
        sliceStartedAt = nil
        stepsInSlice = 0
        blocksInSlice = 0
        bytesInSlice = 0
        isCancelled = true
        epoch &+= 1
    }

    /// Starts a new session/replan generation with empty queues.
    mutating func reset() {
        self = RichTextWarmupPolicy(configuration: configuration)
        epoch &+= 1
    }

    // MARK: Work slicing

    mutating func beginSlice(at now: TimeInterval) {
        sliceStartedAt = now
        stepsInSlice = 0
        blocksInSlice = 0
        bytesInSlice = 0
    }

    /// Returns the next unit of work, or nil when this slice's budget is spent
    /// / the scheduler is paused or cancelled / the queues are empty.
    mutating func nextStep(at now: TimeInterval) -> Step? {
        guard !isCancelled, !isPaused, let sliceStartedAt else { return nil }
        if stepsInSlice > 0 {
            let elapsed = max(0, now - sliceStartedAt)
            let budget = max(0, configuration.maxWorkMilliseconds) / 1000.0
            if budget > 0, elapsed >= budget { return nil }
            if blocksInSlice >= max(1, configuration.maxBlocksPerSlice) { return nil }
        }
        guard let selection = peekSelection() else { return nil }
        let step = selection.step
        if stepsInSlice > 0,
           bytesInSlice > 0,
           configuration.maxUTF8BytesPerSlice > 0,
           bytesInSlice + step.stepUTF8Bytes > configuration.maxUTF8BytesPerSlice {
            return nil
        }
        consume(selection, step: step)
        return step
    }

    private struct Selection {
        let phase: RichTextWarmupPhase
        let step: Step
    }

    private func peekSelection() -> Selection? {
        for phase in RichTextWarmupPhase.allCases {
            let queue = queue(for: phase)
            guard let head = queue.first else { continue }
            let stage = min(head.nextStage, max(0, head.entry.stageCount - 1))
            let stageCount = max(1, head.entry.stageCount)
            let stepBytes = Int((Double(head.entry.utf8Bytes) / Double(stageCount)).rounded(.up))
            let step = Step(entryID: head.entry.id, phase: phase, stageIndex: stage,
                            stageCount: stageCount, stepUTF8Bytes: max(0, stepBytes))
            return Selection(phase: phase, step: step)
        }
        return nil
    }

    private func queue(for phase: RichTextWarmupPhase) -> [Pending] {
        switch phase {
        case .visible: return visible
        case .adjacent: return adjacent
        case .idle: return idle
        }
    }

    private mutating func consume(_ selection: Selection, step: Step) {
        stepsInSlice += 1
        bytesInSlice += step.stepUTF8Bytes
        completedSteps += 1
        switch selection.phase {
        case .visible:
            var queue = visible
            consumeHead(&queue, step: step)
            visible = queue
        case .adjacent:
            var queue = adjacent
            consumeHead(&queue, step: step)
            adjacent = queue
        case .idle:
            var queue = idle
            consumeHead(&queue, step: step)
            idle = queue
        }
    }

    private mutating func consumeHead(_ queue: inout [Pending], step: Step) {
        guard !queue.isEmpty else { return }
        if step.isFinalStage {
            queue.removeFirst()
            blocksInSlice += 1
            completedBlocks += 1
        } else {
            queue[0].nextStage = step.stageIndex + 1
        }
    }
}
