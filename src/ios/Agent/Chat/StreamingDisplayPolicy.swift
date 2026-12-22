import Foundation

// P4 (R18): Foundation-only streaming display policies.
//
// Compiled into the app and, separately, with
// `R18StreamingDisplayPolicyTests.swift` as a real executable harness. Keeping
// these state machines free of UIKit lets us test ordering, generations,
// coalescing and final-text equality without a simulator.

// MARK: - Thinking delta coalescing (stream side)

enum ThinkingFlushTrigger: Equatable, Sendable {
    /// First visible delta of a thinking segment: open/show it immediately.
    case firstSegment
    /// Buffered long enough in wall time.
    case time
    /// Buffered enough UTF-16 units.
    case size
    /// A text/tool block (or another thinking segment) is starting.
    case blockChange
    /// Stream reached its normal end.
    case streamEnd
    /// User stopped the turn / task cancellation.
    case cancelled
    /// Transport or provider error interrupted the stream.
    case error
}

/// Buffers thinking deltas on the stream producer side so a single-character
/// stream does not hop to the MainActor (or publish) per token. The buffer is
/// flushed on the first delta, on the time/size thresholds, and is forced at
/// every block boundary and terminal outcome. `drain` preserves exact order and
/// bytes: no whitespace trimming/normalization happens here.
struct ThinkingDeltaCoalescer {
    let timeThreshold: TimeInterval
    let utf16Threshold: Int

    private(set) var pending: String = ""
    private(set) var pendingUTF16: Int = 0
    private(set) var segmentOpen: Bool = false
    private(set) var lastFlushAt: TimeInterval?
    private(set) var totalUTF16: Int = 0

    init(timeThreshold: TimeInterval = 0.25, utf16Threshold: Int = 512) {
        self.timeThreshold = timeThreshold
        self.utf16Threshold = utf16Threshold
    }

    var hasPending: Bool { pendingUTF16 > 0 }

    /// Adds one delta and returns the trigger that requires a flush now, or nil
    /// when the caller may keep buffering. Setting `segmentOpen` on the first
    /// delta means a burst of first tokens before the MainActor hop cannot all
    /// be mistaken for "first segment".
    mutating func append(_ delta: String, now: TimeInterval) -> ThinkingFlushTrigger? {
        guard !delta.isEmpty else { return nil }
        pending += delta
        let units = delta.utf16.count
        pendingUTF16 += units
        totalUTF16 += units
        if !segmentOpen {
            segmentOpen = true
            return .firstSegment
        }
        if utf16Threshold > 0, pendingUTF16 >= utf16Threshold {
            return .size
        }
        if let last = lastFlushAt, timeThreshold > 0, now - last >= timeThreshold {
            return .time
        }
        return nil
    }

    /// Takes the currently buffered text. Passing `now` refreshes the time
    /// throttle anchor.
    mutating func drain(now: TimeInterval? = nil) -> String {
        let out = pending
        pending = ""
        pendingUTF16 = 0
        if let now { lastFlushAt = now }
        return out
    }

    /// Forced boundary flush. End-of-segment outcomes also close the segment so
    /// the first delta of the next segment is flushed immediately again.
    @discardableResult
    mutating func forceFlush(_ trigger: ThinkingFlushTrigger, now: TimeInterval) -> String {
        let out = drain(now: now)
        switch trigger {
        case .blockChange, .streamEnd, .cancelled, .error:
            segmentOpen = false
            lastFlushAt = nil
        case .firstSegment, .time, .size:
            break
        }
        return out
    }

    mutating func reset() {
        pending = ""
        pendingUTF16 = 0
        segmentOpen = false
        lastFlushAt = nil
        totalUTF16 = 0
    }
}

// MARK: - Single-flight snapshot parsing / generation guard

/// Per-block display scheduler state: at most ONE Markdown parse in flight and
/// at most ONE latest waiting snapshot. Every submission gets a monotonically
/// increasing generation; completions carrying an older generation are
/// discarded by the caller (they may still be used to start the waiting latest
/// snapshot, but never applied to the block).
struct StreamingSnapshotCoalescer {
    struct Snapshot: Equatable, Sendable {
        let generation: UInt64
        let text: String
        let cacheAttributedString: Bool
        let requestScroll: Bool
    }

    enum Completion: Equatable, Sendable {
        /// Unknown block or a completion that was already superseded/invalidated.
        case none
        /// This parse is the newest snapshot: apply it to the block.
        case apply(Snapshot)
        /// This parse was late; discard its result and parse `next` instead.
        case stale(next: Snapshot)
    }

    private struct State {
        var inFlight: Snapshot?
        var latest: Snapshot?
        var nextGeneration: UInt64 = 0
    }

    private var states: [UUID: State] = [:]

    var inFlightCount: Int {
        states.values.reduce(0) { $0 + ($1.inFlight == nil ? 0 : 1) }
    }

    func inFlightSnapshot(for blockId: UUID) -> Snapshot? {
        states[blockId]?.inFlight
    }

    func latestSnapshot(for blockId: UUID) -> Snapshot? {
        states[blockId]?.latest
    }

    var blockIds: [UUID] { Array(states.keys) }

    /// Records a snapshot. Returns it when the caller should start a parse
    /// immediately (no parse in flight for this block), or nil when it was
    /// stored as the one latest waiting snapshot.
    mutating func submit(blockId: UUID, text: String, cacheAttributedString: Bool,
                         requestScroll: Bool) -> Snapshot? {
        var state = states[blockId] ?? State()
        state.nextGeneration &+= 1
        let snapshot = Snapshot(generation: state.nextGeneration, text: text,
                                cacheAttributedString: cacheAttributedString,
                                requestScroll: requestScroll)
        if state.inFlight != nil {
            state.latest = snapshot
            states[blockId] = state
            return nil
        }
        state.inFlight = snapshot
        states[blockId] = state
        return snapshot
    }

    /// Hands a snapshot back to the waiting slot without parsing it (UI is
    /// suspended, or the parser is paused). Older waiting snapshots are replaced.
    mutating func deferLaunch(blockId: UUID, snapshot: Snapshot) {
        guard var state = states[blockId] else { return }
        if state.inFlight?.generation == snapshot.generation {
            state.inFlight = nil
        }
        if state.latest == nil || (state.latest?.generation ?? 0) < snapshot.generation {
            state.latest = snapshot
        }
        states[blockId] = state
    }

    /// After a pause lifts, promotes the waiting latest snapshot to in-flight
    /// and returns it to parse. Returns nil if nothing is waiting or a parse is
    /// already in flight.
    mutating func resume(blockId: UUID) -> Snapshot? {
        guard var state = states[blockId], state.inFlight == nil, let latest = state.latest else { return nil }
        state.latest = nil
        state.inFlight = latest
        states[blockId] = state
        return latest
    }

    /// Marks the completion of `generation`. A stale completion yields
    /// `.stale(next:)` and promotes the waiting snapshot so at most one parse
    /// remains in flight; an invalidated/unknown completion yields `.none`.
    mutating func complete(blockId: UUID, generation: UInt64) -> Completion {
        guard var state = states[blockId], let finished = state.inFlight,
              finished.generation == generation else { return .none }
        state.inFlight = nil
        if let latest = state.latest {
            state.latest = nil
            state.inFlight = latest
            states[blockId] = state
            return .stale(next: latest)
        }
        states[blockId] = state
        return .apply(finished)
    }

    /// Direct final writes call this so any late parse completion is ignored.
    mutating func invalidate(blockId: UUID) {
        states.removeValue(forKey: blockId)
    }

    mutating func removeAll() {
        states.removeAll(keepingCapacity: false)
    }
}

// MARK: - Deferred streaming text updates (ordered keys + union flags)

struct StreamingTextSnapshot<Payload> {
    let messageId: UUID
    let blockId: UUID
    let text: String
    let payload: Payload?
    let cacheAttributedString: Bool
}

/// Ordered-by-first-insertion map of deferred updates. Re-enqueueing the same
/// (messageId, blockId) is an O(1) dictionary lookup: it replaces the text in
/// place, keeps its original drain position, and ORs the final-cache flag
/// (union: once any snapshot asked for a final attributed cache, the merged
/// update still asks for it).
struct DeferredStreamingTextQueue<Payload> {
    struct Key: Hashable {
        let messageId: UUID
        let blockId: UUID
    }

    private(set) var keys: [Key] = []
    private var storage: [Key: StreamingTextSnapshot<Payload>] = [:]
    private var indexByKey: [Key: Int] = [:]

    var isEmpty: Bool { keys.isEmpty }
    var count: Int { keys.count }

    mutating func enqueue(_ snapshot: StreamingTextSnapshot<Payload>) {
        let key = Key(messageId: snapshot.messageId, blockId: snapshot.blockId)
        if let position = indexByKey[key], let old = storage[key] {
            let payload: Payload? = snapshot.text == old.text ? (snapshot.payload ?? old.payload) : snapshot.payload
            storage[key] = StreamingTextSnapshot(
                messageId: snapshot.messageId,
                blockId: snapshot.blockId,
                text: snapshot.text,
                payload: payload,
                cacheAttributedString: old.cacheAttributedString || snapshot.cacheAttributedString
            )
            keys[position] = key
        } else {
            indexByKey[key] = keys.count
            keys.append(key)
            storage[key] = snapshot
        }
    }

    /// Removes and returns all pending updates in first-insertion order.
    mutating func drain() -> [StreamingTextSnapshot<Payload>] {
        let out = keys.compactMap { storage[$0] }
        keys.removeAll(keepingCapacity: false)
        storage.removeAll(keepingCapacity: false)
        indexByKey.removeAll(keepingCapacity: false)
        return out
    }

    mutating func removeAll() {
        keys.removeAll(keepingCapacity: false)
        storage.removeAll(keepingCapacity: false)
        indexByKey.removeAll(keepingCapacity: false)
    }
}

// MARK: - Follow-scroll gate

enum StreamingScrollPolicy {
    /// Streaming may move the viewport only while following the bottom. An
    /// off-bottom reader keeps focus (the list also requires auto scroll mode).
    static func shouldFollow(requestScroll: Bool, isNearBottom: Bool, scrollModeIsAuto: Bool = true) -> Bool {
        requestScroll && isNearBottom && scrollModeIsAuto
    }
}
