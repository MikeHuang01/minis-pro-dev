import Foundation

// R20 A6/A12: per-slot tool preview coalescing with a single shared UI frame
// budget. This type is pure and generic over the display payload; it never
// keeps a ring of accumulated JSON or tool arguments. Callers keep the full
// argument object in their protocol assembler and pass only bounded display
// fields here. Terminal delivery is unconditional and returns the caller's
// complete final payload without truncation.

enum ToolPreviewThrottleClass: Equatable, Sendable {
    case fileMutation
    case standard
}

/// Diagnostic-only tail snapshots for streamed tool arguments. Full arguments
/// remain in the protocol assembler; retained previews are bounded by count
/// and UTF-8 bytes per tool ID.
struct BoundedToolInputPreviewRings {
    private(set) var entriesByTool: [String: [String]] = [:]
    private var bytesByTool: [String: Int] = [:]
    private var nextSampleAt: [String: TimeInterval] = [:]
    let maximumEntries: Int
    let maximumBytesPerTool: Int
    let sampleInterval: TimeInterval

    init(maximumEntries: Int = 10, maximumBytesPerTool: Int = 64 * 1024,
         sampleInterval: TimeInterval = 0.2) {
        self.maximumEntries = max(1, maximumEntries)
        self.maximumBytesPerTool = max(0, maximumBytesPerTool)
        self.sampleInterval = max(0, sampleInterval)
    }

    var toolCount: Int { entriesByTool.count }
    func retainedBytes(for toolID: String) -> Int { bytesByTool[toolID, default: 0] }

    @discardableResult
    mutating func append(_ accumulated: String, for toolID: String,
                         at now: TimeInterval, force: Bool = false) -> Bool {
        guard maximumBytesPerTool > 0 else { return false }
        if !force, now < nextSampleAt[toolID, default: -.greatestFiniteMagnitude] { return false }
        nextSampleAt[toolID] = now + sampleInterval
        let entry = Self.utf8Suffix(accumulated, maximumBytes: maximumBytesPerTool)
        var entries = entriesByTool[toolID, default: []]
        var byteCount = bytesByTool[toolID, default: 0]
        entries.append(entry)
        byteCount += entry.utf8.count
        while entries.count > maximumEntries || byteCount > maximumBytesPerTool {
            byteCount -= entries.removeFirst().utf8.count
        }
        entriesByTool[toolID] = entries
        bytesByTool[toolID] = byteCount
        return true
    }

    mutating func drain(for toolID: String) -> [String] {
        bytesByTool.removeValue(forKey: toolID)
        nextSampleAt.removeValue(forKey: toolID)
        return entriesByTool.removeValue(forKey: toolID) ?? []
    }

    mutating func reap(keeping activeToolIDs: Set<String>) {
        entriesByTool = entriesByTool.filter { activeToolIDs.contains($0.key) }
        bytesByTool = bytesByTool.filter { activeToolIDs.contains($0.key) }
        nextSampleAt = nextSampleAt.filter { activeToolIDs.contains($0.key) }
    }

    private static func utf8Suffix(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var suffix: [Unicode.Scalar] = []
        var used = 0
        for scalar in value.unicodeScalars.reversed() {
            let count = scalar.utf8.count
            guard used + count <= maximumBytes else { break }
            suffix.append(scalar)
            used += count
        }
        return String(String.UnicodeScalarView(suffix.reversed()))
    }
}

struct ToolPreviewFrameConfiguration: Equatable, Sendable {
    var fileMutationInterval: TimeInterval = 1.0
    var standardInterval: TimeInterval = 0.2
    var frameInterval: TimeInterval = 1.0 / 60.0

    init(fileMutationInterval: TimeInterval = 1.0,
         standardInterval: TimeInterval = 0.2,
         frameInterval: TimeInterval = 1.0 / 60.0) {
        self.fileMutationInterval = max(0, fileMutationInterval)
        self.standardInterval = max(0, standardInterval)
        self.frameInterval = max(0, frameInterval)
    }

    func interval(for kind: ToolPreviewThrottleClass) -> TimeInterval {
        switch kind {
        case .fileMutation: return fileMutationInterval
        case .standard: return standardInterval
        }
    }
}

struct ToolPreviewFrameCommit<Payload: Equatable & Sendable>: Equatable, Sendable {
    let slot: String
    let payload: Payload
    let isFinal: Bool
}

struct ToolPreviewFrameCoalescer<Payload: Equatable & Sendable> {
    struct Pending {
        let payload: Payload
        let kind: ToolPreviewThrottleClass
        let sequence: UInt64
    }

    let configuration: ToolPreviewFrameConfiguration
    private(set) var pending: [String: Pending] = [:]
    private var nextAllowed: [String: TimeInterval] = [:]
    private var lastEmitted: [String: Payload] = [:]
    private var lastFrameAt: TimeInterval?
    private var sequence: UInt64 = 0
    private(set) var isVisible = true
    /// Number of updates absorbed while hidden (they were not lost: the latest
    /// value for each slot remains in `pending`).
    private(set) var hiddenCoalescedUpdates = 0

    init(configuration: ToolPreviewFrameConfiguration = .init()) {
        self.configuration = configuration
    }

    var pendingSlotCount: Int { pending.count }

    mutating func setVisible(_ visible: Bool, at now: TimeInterval) {
        isVisible = visible
    }

    private func frameAllows(_ now: TimeInterval) -> Bool {
        guard let lastFrameAt else { return true }
        return now - lastFrameAt >= configuration.frameInterval
    }

    private mutating func emit(_ slot: String, payload: Payload, kind: ToolPreviewThrottleClass,
                               at now: TimeInterval, isFinal: Bool) -> ToolPreviewFrameCommit<Payload> {
        pending.removeValue(forKey: slot)
        if isFinal {
            // Terminal payload is complete and authoritative. Drop references
            // kept for duplicate suppression so large final text is not held
            // by the scheduler after delivery.
            lastEmitted.removeValue(forKey: slot)
            nextAllowed.removeValue(forKey: slot)
        } else {
            lastEmitted[slot] = payload
            nextAllowed[slot] = now + configuration.interval(for: kind)
            lastFrameAt = now
        }
        return ToolPreviewFrameCommit(slot: slot, payload: payload, isFinal: isFinal)
    }

    /// Feeds one latest preview. Returns a commit only when this update is
    /// visible, changed, outside the slot's own interval, and the shared frame
    /// budget allows it. Otherwise the previous pending value for that slot is
    /// replaced and no UI mutation is permitted.
    mutating func submit(slot: String, kind: ToolPreviewThrottleClass, payload: Payload,
                         at now: TimeInterval) -> ToolPreviewFrameCommit<Payload>? {
        sequence &+= 1
        guard isVisible else {
            pending[slot] = Pending(payload: payload, kind: kind, sequence: sequence)
            hiddenCoalescedUpdates &+= 1
            return nil
        }
        let allowed = nextAllowed[slot] ?? -.greatestFiniteMagnitude
        if now >= allowed, frameAllows(now) {
            if lastEmitted[slot] == payload {
                pending.removeValue(forKey: slot)
                return nil
            }
            return emit(slot, payload: payload, kind: kind, at: now, isFinal: false)
        }
        pending[slot] = Pending(payload: payload, kind: kind, sequence: sequence)
        return nil
    }

    /// Emits at most one changed due slot for this frame. While hidden this is
    /// always empty; the latest pending payloads stay intact for resume.
    mutating func flushDue(at now: TimeInterval) -> [ToolPreviewFrameCommit<Payload>] {
        guard isVisible, frameAllows(now) else { return [] }
        var attempts = pending.count
        while attempts > 0, !pending.isEmpty {
            attempts -= 1
            let dueSlots = pending.keys.filter { now >= (nextAllowed[$0] ?? -.greatestFiniteMagnitude) }
            guard let slot = dueSlots.min(by: { lhs, rhs in
                let l = nextAllowed[lhs] ?? -.greatestFiniteMagnitude
                let r = nextAllowed[rhs] ?? -.greatestFiniteMagnitude
                if l != r { return l < r }
                return (pending[lhs]?.sequence ?? 0) < (pending[rhs]?.sequence ?? 0)
            }), let item = pending[slot] else { return [] }
            pending.removeValue(forKey: slot)
            if lastEmitted[slot] == item.payload { continue }
            return [emit(slot, payload: item.payload, kind: item.kind, at: now, isFinal: false)]
        }
        return []
    }

    /// Terminal/cancel delivery. Bypasses visibility, per-slot throttle and the
    /// shared frame budget so the final full payload is never dropped. The
    /// payload is returned verbatim to the caller; no truncation occurs here.
    mutating func finish(slot: String, payload: Payload, at now: TimeInterval) -> ToolPreviewFrameCommit<Payload> {
        pending.removeValue(forKey: slot)
        // Use `.standard` only to satisfy the shared emit signature; finish
        // clears slot state and ignores the interval.
        return emit(slot, payload: payload, kind: .standard, at: now, isFinal: true)
    }

    /// Removes slots that ended without a finish/cancel notification.
    mutating func reap(keeping activeSlots: Set<String>) {
        pending = pending.filter { activeSlots.contains($0.key) }
        nextAllowed = nextAllowed.filter { activeSlots.contains($0.key) }
        lastEmitted = lastEmitted.filter { activeSlots.contains($0.key) }
    }

    mutating func reset() {
        pending.removeAll(keepingCapacity: false)
        nextAllowed.removeAll(keepingCapacity: false)
        lastEmitted.removeAll(keepingCapacity: false)
        lastFrameAt = nil
        sequence = 0
        hiddenCoalescedUpdates = 0
        isVisible = true
    }
}
