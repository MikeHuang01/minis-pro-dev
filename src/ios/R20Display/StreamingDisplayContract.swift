import Foundation

// R20 display identity and scheduling contracts. Foundation-only: the same
// shipping code is compiled into the app and into the executable policy tests.
//
// A display run is bound to one VM instance and one generation of user-visible
// generation work. Block identity deliberately ignores the session handle in
// its hash/equality key: a draft can be promoted to a real session while the
// same run continues. Session validity is a separate synchronous gate against
// R20Core.SessionGenerationStore, so an expired/advanced handle rejects writes
// even if a caller still holds the old token.

struct StreamingDisplayPreferences: Equatable, Sendable {
    var ttsEnabled: Bool
    var smoothStreamingEnabled: Bool
    let smoothMaxLength: Int
    let smoothTickMillis: Double
    let smoothCatchUp: Double

    static let defaults = StreamingDisplayPreferences(
        ttsEnabled: false,
        smoothStreamingEnabled: false,
        smoothMaxLength: 3000,
        smoothTickMillis: 45,
        smoothCatchUp: 0.16
    )
}

/// Quantized, non-content rendering identity shared by Markdown and height
/// caches. Width is kept in half-point buckets; font and display scale use
/// hundredths. The Dynamic Type identity is a small trait label, never text.
/// This key is deliberately independent of run/session tokens and message data.
struct StreamingDisplayMetricsIdentity: Hashable, Sendable {
    let fontSizeBucket: Int
    let layoutWidthBucket: Int
    let displayScaleBucket: Int
    let dynamicTypeIdentity: String

    init(fontSize: CGFloat, layoutWidth: CGFloat, displayScale: CGFloat,
         dynamicTypeIdentity: String) {
        self.fontSizeBucket = Self.bucket(fontSize, multiplier: 100)
        self.layoutWidthBucket = Self.bucket(layoutWidth, multiplier: 2)
        self.displayScaleBucket = Self.bucket(displayScale, multiplier: 100)
        self.dynamicTypeIdentity = dynamicTypeIdentity
    }

    private static func bucket(_ value: CGFloat, multiplier: Double) -> Int {
        let scaled = Double(value) * multiplier
        guard scaled.isFinite else { return 0 }
        let bound = Double(Int.max / 4)
        return Int(min(max(scaled.rounded(), -bound), bound))
    }
}

/// Thread-safe snapshot read by the stream producer without hopping to the
/// MainActor for every delta. UserDefaults writes are observed and collapsed
/// into this one value; callers may also call refresh() at a turn boundary.
final class StreamingDisplayPreferenceHub: @unchecked Sendable {
    static let shared = StreamingDisplayPreferenceHub()
    static let ttsDefaultsKey = "voice.output.readRepliesAloud"
    static let smoothDefaultsKey = "chat.smoothStreaming"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var snapshot: StreamingDisplayPreferences
    private var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.snapshot = Self.read(from: defaults)
        self.observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private static func read(from defaults: UserDefaults) -> StreamingDisplayPreferences {
        StreamingDisplayPreferences(
            ttsEnabled: defaults.bool(forKey: ttsDefaultsKey),
            smoothStreamingEnabled: defaults.bool(forKey: smoothDefaultsKey),
            smoothMaxLength: 3000,
            smoothTickMillis: 45,
            smoothCatchUp: 0.16
        )
    }

    var current: StreamingDisplayPreferences {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    func refresh() {
        let next = Self.read(from: defaults)
        lock.lock()
        snapshot = next
        lock.unlock()
    }
}

struct DisplayRunToken: Hashable, Sendable {
    let vmInstance: String
    let runGeneration: UInt64
    let sessionHandle: SessionHandle?

    init(vmInstance: String, runGeneration: UInt64, sessionHandle: SessionHandle? = nil) {
        self.vmInstance = vmInstance
        self.runGeneration = runGeneration
        self.sessionHandle = sessionHandle
    }
}

/// Process-local test seam. Production callers never set it (defaults to nil);
/// when nil visibility uses UIApplication + ViewModelCache directly.
enum StreamingDisplayTestHooks {
    private static let lock = NSLock()
    private static var _activeOverride: Bool?
    static var activeOverride: Bool? {
        get { lock.lock(); defer { lock.unlock() }; return _activeOverride }
        set { lock.lock(); _activeOverride = newValue; lock.unlock() }
    }
}

/// `Hashable`/`Equatable` intentionally key on the immutable run identity and
/// message/block ids. The session handle remains on `run` for the explicit
/// privacy gate; it is not part of the scheduler dictionary key so draft
/// promotion does not orphan an in-flight parse.
struct DisplayBlockToken: Hashable, Sendable {
    let run: DisplayRunToken
    let messageId: UUID
    let blockId: UUID

    init(run: DisplayRunToken, messageId: UUID, blockId: UUID) {
        self.run = run
        self.messageId = messageId
        self.blockId = blockId
    }

    static func == (lhs: DisplayBlockToken, rhs: DisplayBlockToken) -> Bool {
        lhs.run.vmInstance == rhs.run.vmInstance
            && lhs.run.runGeneration == rhs.run.runGeneration
            && lhs.messageId == rhs.messageId
            && lhs.blockId == rhs.blockId
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(run.vmInstance)
        hasher.combine(run.runGeneration)
        hasher.combine(messageId)
        hasher.combine(blockId)
    }
}

enum StreamingParsePriority: Int, Equatable, Sendable {
    case background = 0
    case visible = 1
}

// MARK: - Token-aware single-flight / latest snapshot coalescer

struct DisplaySnapshot: Equatable, Sendable {
    let generation: UInt64
    let text: String
    let cacheAttributedString: Bool
    let requestScroll: Bool
}

struct TokenizedStreamingCoalescer {
    enum Completion: Equatable, Sendable {
        case none
        case apply(DisplaySnapshot)
        case stale(next: DisplaySnapshot)
    }

    private struct State {
        var inFlight: DisplaySnapshot?
        var latest: DisplaySnapshot?
        var nextGeneration: UInt64 = 0
    }

    private var states: [DisplayBlockToken: State] = [:]
    /// Monotonic per-token floor survives invalidate/removeAll. Without it a
    /// late completion for a discarded generation could match a recycled
    /// block/run token after teardown restarted numbering at one.
    private var generationFloor: [DisplayBlockToken: UInt64] = [:]

    var inFlightCount: Int {
        states.values.reduce(0) { $0 + ($1.inFlight == nil ? 0 : 1) }
    }

    var waitingCount: Int {
        states.values.reduce(0) { $0 + ($1.latest == nil ? 0 : 1) }
    }

    var allTokens: [DisplayBlockToken] { Array(states.keys) }

    func inFlight(for token: DisplayBlockToken) -> DisplaySnapshot? {
        states[token]?.inFlight
    }

    func latest(for token: DisplayBlockToken) -> DisplaySnapshot? {
        states[token]?.latest
    }

    /// Stores the newest full-text snapshot. Returns a snapshot only when the
    /// caller should launch it now; otherwise it replaced the single waiting
    /// latest slot for this exact block/run token.
    mutating func submit(_ token: DisplayBlockToken, text: String,
                         cacheAttributedString: Bool, requestScroll: Bool) -> DisplaySnapshot? {
        let isNewState = states[token] == nil
        var state = states[token] ?? State()
        if isNewState { state.nextGeneration = generationFloor[token] ?? 0 }
        state.nextGeneration &+= 1
        if state.nextGeneration == 0 { state.nextGeneration = 1 }
        generationFloor[token] = state.nextGeneration
        let snapshot = DisplaySnapshot(
            generation: state.nextGeneration,
            text: text,
            cacheAttributedString: cacheAttributedString,
            requestScroll: requestScroll
        )
        if state.inFlight != nil {
            state.latest = snapshot
            states[token] = state
            return nil
        }
        // A fresh parse supersedes any older waiting snapshot parked while
        // paused; otherwise a late old completion could promote its prefix.
        state.latest = nil
        state.inFlight = snapshot
        states[token] = state
        return snapshot
    }

    /// Puts a snapshot back in the single waiting slot without parsing it.
    mutating func deferLaunch(_ token: DisplayBlockToken, snapshot: DisplaySnapshot) {
        guard var state = states[token] else { return }
        if state.inFlight?.generation == snapshot.generation {
            state.inFlight = nil
        }
        if state.latest == nil || (state.latest?.generation ?? 0) < snapshot.generation {
            state.latest = snapshot
        }
        states[token] = state
    }

    mutating func resume(_ token: DisplayBlockToken) -> DisplaySnapshot? {
        guard var state = states[token], state.inFlight == nil,
              let latest = state.latest else { return nil }
        state.latest = nil
        state.inFlight = latest
        states[token] = state
        return latest
    }

    mutating func complete(_ token: DisplayBlockToken, generation: UInt64) -> Completion {
        guard var state = states[token], let finished = state.inFlight,
              finished.generation == generation else { return .none }
        state.inFlight = nil
        if let latest = state.latest {
            state.latest = nil
            state.inFlight = latest
            states[token] = state
            return .stale(next: latest)
        }
        states[token] = state
        return .apply(finished)
    }

    mutating func invalidate(_ token: DisplayBlockToken) {
        states.removeValue(forKey: token)
    }

    mutating func removeAll() {
        states.removeAll(keepingCapacity: false)
    }
}

// MARK: - Token-aware ordered deferred queue

struct TokenizedStreamingTextSnapshot<Payload> {
    let token: DisplayBlockToken
    let text: String
    let payload: Payload?
    let cacheAttributedString: Bool
    let requestScroll: Bool
}

/// First-insertion ordered, O(1) replacement by full block token. The final
/// cache flag and scroll request are unioned so a later non-final snapshot can
/// never erase a final request that arrived first. Payload is retained only
/// when it belongs to exactly the same full text.
struct TokenizedDeferredStreamingQueue<Payload> {
    private(set) var keys: [DisplayBlockToken] = []
    private var storage: [DisplayBlockToken: TokenizedStreamingTextSnapshot<Payload>] = [:]

    var isEmpty: Bool { keys.isEmpty }
    var count: Int { keys.count }

    mutating func enqueue(_ snapshot: TokenizedStreamingTextSnapshot<Payload>) {
        let token = snapshot.token
        if let old = storage[token] {
            let payload: Payload? = snapshot.text == old.text ? (snapshot.payload ?? old.payload) : snapshot.payload
            storage[token] = TokenizedStreamingTextSnapshot(
                token: token,
                text: snapshot.text,
                payload: payload,
                cacheAttributedString: old.cacheAttributedString || snapshot.cacheAttributedString,
                requestScroll: old.requestScroll || snapshot.requestScroll
            )
        } else {
            keys.append(token)
            storage[token] = snapshot
        }
    }

    mutating func remove(where shouldRemove: (DisplayBlockToken) -> Bool) {
        guard !keys.isEmpty else { return }
        let before = keys.count
        keys.removeAll(where: shouldRemove)
        guard keys.count != before else { return }
        storage = storage.filter { !shouldRemove($0.key) }
    }

    mutating func drain() -> [TokenizedStreamingTextSnapshot<Payload>] {
        let out = keys.compactMap { storage[$0] }
        keys.removeAll(keepingCapacity: false)
        storage.removeAll(keepingCapacity: false)
        return out
    }

    mutating func removeAll() {
        keys.removeAll(keepingCapacity: false)
        storage.removeAll(keepingCapacity: false)
    }
}

// MARK: - Admission policy for the shared worker pool

/// Pure admission/selection policy used by the real parse pool. At most
/// `maxWorkers` jobs are active across every session; the on-screen run wins
/// over background work, and FIFO breaks ties within a priority.
struct StreamingParseAdmissionPolicy {
    struct Job: Equatable, Sendable {
        let id: UUID
        let priority: StreamingParsePriority
        let sequence: UInt64
    }

    let maxWorkers: Int
    private(set) var active: [UUID] = []
    private(set) var waiting: [Job] = []
    private var nextSequence: UInt64 = 0

    init(maxWorkers: Int = 2) {
        self.maxWorkers = max(1, maxWorkers)
    }

    var activeCount: Int { active.count }
    var waitingCount: Int { waiting.count }
    var hasCapacity: Bool { active.count < maxWorkers }

    mutating func enqueue(id: UUID, priority: StreamingParsePriority) -> Job {
        nextSequence &+= 1
        let job = Job(id: id, priority: priority, sequence: nextSequence)
        waiting.append(job)
        return job
    }

    /// Picks the next admissible waiting job when capacity exists.
    mutating func admitNext() -> UUID? {
        guard hasCapacity, !waiting.isEmpty else { return nil }
        var best = 0
        for index in waiting.indices.dropFirst() {
            let a = waiting[index], b = waiting[best]
            if a.priority.rawValue > b.priority.rawValue
                || (a.priority == b.priority && a.sequence < b.sequence) {
                best = index
            }
        }
        let job = waiting.remove(at: best)
        active.append(job.id)
        return job.id
    }

    mutating func finish(_ id: UUID) {
        active.removeAll { $0 == id }
    }

    mutating func cancel(_ id: UUID) -> Bool {
        if active.contains(id) {
            active.removeAll { $0 == id }
            return true
        }
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index)
            return false
        }
        return false
    }

    mutating func cancelAll() -> (active: [UUID], waiting: [UUID]) {
        let result = (active, waiting.map(\.id))
        active.removeAll(keepingCapacity: false)
        waiting.removeAll(keepingCapacity: false)
        return result
    }
}
