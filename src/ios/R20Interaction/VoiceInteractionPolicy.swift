import Foundation

// R20 U8 · pure input / ASR-lifecycle contracts. UIKit owns hit testing, but
// the shipping MicButton and VoiceInputViewModel call these same types.

struct VoicePoint: Equatable, Sendable {
    let x: Double
    let y: Double
}

struct VoicePressPolicy: Equatable, Sendable {
    static let defaultMaxDuration: TimeInterval = 0.8
    static let defaultMaxTravel: Double = 10
    static let defaultTapSlop: Double = 4
    static let defaultDiameter: Double = 34
    static let defaultHitDiameter: Double = 44
    static let defaultMinHitGap: Double = 6

    let diameter: Double
    let hitDiameter: Double
    let maxDuration: TimeInterval
    let maxTravel: Double
    let tapSlop: Double
    let minHitGap: Double

    init(diameter: Double = Self.defaultDiameter, hitDiameter: Double = Self.defaultHitDiameter,
         maxDuration: TimeInterval = Self.defaultMaxDuration, maxTravel: Double = Self.defaultMaxTravel,
         tapSlop: Double = Self.defaultTapSlop, minHitGap: Double = Self.defaultMinHitGap) {
        self.diameter = diameter
        self.hitDiameter = hitDiameter
        self.maxDuration = maxDuration
        self.maxTravel = maxTravel
        self.tapSlop = tapSlop
        self.minHitGap = minHitGap
    }

    /// The enlarged 44 pt interaction target expands symmetrically, but the
    /// visual circle stays 34 pt. A composer should budget hitDiameter+minHitGap
    /// from this button to the text editor. It must never overlap the editor.
    var visualRadius: Double { diameter / 2 }
    var hitRadius: Double { hitDiameter / 2 }
    var requiredComposerSpace: Double { hitDiameter + minHitGap }

    /// A press is eligible only when it began inside the enlarged control
    /// target (never an arbitrary location later reported by SwiftUI).
    static func hitOrigin(_ point: VoicePoint, policy: VoicePressPolicy = .init()) -> Bool {
        let r = policy.hitRadius
        let dx = point.x - r, dy = point.y - r
        return dx.isFinite && dy.isFinite && dx * dx + dy * dy <= r * r
    }
}

struct VoicePressSample: Equatable, Sendable {
    let location: VoicePoint
    let startedAt: TimeInterval
    let now: TimeInterval
    let origin: VoicePoint
}

/// State belongs to one physical contact sequence. An interruption, scene
/// transition, editor edit or new owner cancels it permanently. It cannot be
/// revived by a final sample that happens to be back inside the circle.
struct VoicePressGesture: Equatable, Sendable {
    enum CancelReason: String, Equatable, Sendable {
        case wrongOwner, outsideAtStart, leftTarget, longPress, movedDuringPress
        case cancelledBySystem, leftForeground, editorBecameActive, duplicatePress, reentered
    }
    enum End: Equatable, Sendable {
        case activate
        case rejected(CancelReason)
        case cancelled(CancelReason)
    }

    let policy: VoicePressPolicy
    private(set) var contactID: UInt64?
    private(set) var origin: VoicePoint?
    private(set) var maximumTravel: Double = 0
    private(set) var cancelReason: CancelReason?
    private(set) var isPressing = false
    private var nextContact: UInt64 = 0

    init(policy: VoicePressPolicy = .init()) {
        self.policy = policy
    }

    private func isInsideHitTarget(_ point: VoicePoint) -> Bool {
        let r = policy.hitRadius
        let dx = point.x - r, dy = point.y - r
        return dx.isFinite && dy.isFinite && dx * dx + dy * dy <= r * r
    }

    mutating func began(fromButton: Bool, location: VoicePoint, origin: VoicePoint,
                        at timestamp: TimeInterval) -> UInt64? {
        if contactID != nil || isPressing { _ = cancel(.duplicatePress) }
        nextContact &+= 1
        if nextContact == 0 { nextContact = 1 }
        contactID = nextContact
        self.origin = origin
        maximumTravel = 0
        cancelReason = nil
        guard fromButton else { return cancel(.wrongOwner) ?? contactID }
        guard timestamp.isFinite else { return cancel(.outsideAtStart) ?? contactID }
        guard VoicePressPolicy.hitOrigin(origin, policy: policy) else { return cancel(.outsideAtStart) ?? contactID }
        guard isInsideHitTarget(location) else { return cancel(.leftTarget) ?? contactID }
        isPressing = true
        return contactID
    }

    @discardableResult
    mutating func changed(_ sample: VoicePressSample) -> Bool {
        guard isPressing, cancelReason == nil, sample.startedAt.isFinite, sample.now.isFinite else { return false }
        let dx = sample.location.x - sample.origin.x
        let dy = sample.location.y - sample.origin.y
        guard dx.isFinite, dy.isFinite else { _ = cancel(.leftTarget); return false }
        maximumTravel = max(maximumTravel, hypot(Double(dx), Double(dy)))
        guard isInsideHitTarget(sample.location) else { _ = cancel(.leftTarget); return false }
        guard maximumTravel <= policy.maxTravel else { _ = cancel(.movedDuringPress); return false }
        guard sample.now >= sample.startedAt,
              sample.now - sample.startedAt <= policy.maxDuration else { _ = cancel(.longPress); return false }
        return true
    }

    @discardableResult
    mutating func cancel(_ reason: CancelReason) -> End? {
        guard isPressing || contactID != nil else { return nil }
        isPressing = false
        cancelReason = reason
        return .cancelled(reason)
    }

    /// onEnded is consumed only if this contact is still the active, uncancelled
    /// press. A long press may not "activate early"; it must end with no mic.
    mutating func ended(_ sample: VoicePressSample) -> End {
        guard isPressing, cancelReason == nil else {
            let reason = cancelReason ?? .cancelledBySystem
            contactID = nil
            isPressing = false
            return .rejected(reason)
        }
        guard sample.startedAt.isFinite, sample.now.isFinite else {
            return finish(.cancelled(.cancelledBySystem))
        }
        let dx = sample.location.x - sample.origin.x
        let dy = sample.location.y - sample.origin.y
        maximumTravel = max(maximumTravel, dx.isFinite && dy.isFinite ? hypot(Double(dx), Double(dy)) : .infinity)
        let elapsed = sample.now - sample.startedAt
        if maximumTravel > policy.maxTravel { return finish(.rejected(.movedDuringPress)) }
        if elapsed < 0 || elapsed > policy.maxDuration { return finish(.rejected(.longPress)) }
        if !isInsideHitTarget(sample.location) { return finish(.rejected(.leftTarget)) }
        return finish(.activate)
    }

    private mutating func finish(_ end: End) -> End {
        contactID = nil
        isPressing = false
        return end
    }

    /// Explicit app lifecycle / editor cancellation. It also handles the
    /// SwiftUI synthetic onEnded after a cancelled touch.
    mutating func systemCancelled(_ reason: CancelReason = .cancelledBySystem) {
        _ = cancel(reason)
    }
}

struct VoiceTranscriptionID: Hashable, Sendable {
    let owner: UInt64
    let generation: UInt64
    let sequence: UInt64
}

/// Counts actual in-flight tasks by identity, not a raw integer decremented by
/// whichever completion arrives last. Old results can never submit or decrement
/// a newer capture. This is not the user_ask timeout; audio silence protection
/// remains a separate recorder-side mechanism.
struct VoiceTranscriptionLedger: Equatable, Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var inFlight: [UInt64: UInt64] = [:]
    private var nextSequence: UInt64 = 0

    mutating func register() -> VoiceTranscriptionID {
        nextSequence &+= 1
        if nextSequence == 0 { nextSequence = 1 }
        let id = VoiceTranscriptionID(owner: nextSequence, generation: generation, sequence: nextSequence)
        inFlight[id.owner] = id.generation
        return id
    }

    func acceptsResult(_ id: VoiceTranscriptionID) -> Bool {
        id.generation == generation && inFlight[id.owner] == id.generation
    }

    /// Returns true once, only for a task still active in the current
    /// generation. Cancelling/rearming increments generation, clears the set,
    /// and cannot make an old completion count as a new task.
    @discardableResult
    mutating func finish(_ id: VoiceTranscriptionID) -> Bool {
        guard acceptsResult(id) else { return false }
        inFlight.removeValue(forKey: id.owner)
        return true
    }

    mutating func invalidate() {
        generation &+= 1
        if generation == 0 { generation = 1 }
        inFlight.removeAll()
    }
}

/// One-shot launch guard for async microphone permission/authorization flows.
/// A late `true` from a closed page cannot start audio in a new owner.
struct VoiceStartIntent: Equatable, Sendable {
    private(set) var epoch: UInt64 = 0
    private(set) var activeRequest: UInt64?

    mutating func begin() -> UInt64? {
        guard activeRequest == nil else { return nil }
        epoch &+= 1
        if epoch == 0 { epoch = 1 }
        activeRequest = epoch
        return epoch
    }

    func isCurrent(_ id: UInt64) -> Bool { activeRequest == id }
    mutating func cancel() { activeRequest = nil; epoch &+= 1; if epoch == 0 { epoch = 1 } }
    @discardableResult mutating func consume(_ id: UInt64) -> Bool {
        guard isCurrent(id) else { return false }
        activeRequest = nil
        return true
    }
}

enum VoiceBackgroundAction: Equatable, Sendable {
    case none
    case cancelPendingStart
    case stopCapture
}

enum VoiceBackgroundPolicy {
    /// Do not wait for a timer while the app is suspended. A pending permission
    /// or start must be cancelled immediately and a live recording stopped; the
    /// existing short background auto-stop remains for an engine that keeps
    /// running long enough to fire it.
    static func action(hasPendingStart: Bool, isRecording: Bool) -> VoiceBackgroundAction {
        if hasPendingStart { return .cancelPendingStart }
        if isRecording { return .stopCapture }
        return .none
    }
}
