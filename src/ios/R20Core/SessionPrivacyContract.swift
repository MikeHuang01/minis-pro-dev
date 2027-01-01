import Foundation
import CoreFoundation

// R20 mobile-v2 shared contracts. Foundation-only so pure policies can be
// exercised without booting UIKit, a provider, or the agent runtime.

enum SessionDomain: String, Codable, Hashable, Sendable {
    case persistent
    case ephemeral
}

/// Identity captured before asynchronous work starts. Never infer a session's
/// domain from whichever conversation happens to be on screen when a callback
/// resumes. The generation is local to this installation and is never synced.
struct SessionHandle: Codable, Hashable, Sendable {
    let domain: SessionDomain
    let id: String
    let generation: UInt64

    init(domain: SessionDomain = .persistent, id: String, generation: UInt64 = 1) {
        self.domain = domain
        self.id = id
        self.generation = generation == 0 ? 1 : generation
    }

    var isEphemeral: Bool { domain == .ephemeral }
}

struct TurnKey: Codable, Hashable, Sendable {
    let handle: SessionHandle
    let runID: String
}

struct BatchKey: Codable, Hashable, Sendable {
    let turn: TurnKey
    let step: Int
}

/// A provider's native call id is protocol data and may repeat after sanitising.
/// The slot is allocated once when the call starts and is unique inside a batch.
struct CallKey: Codable, Hashable, Sendable {
    let batch: BatchKey
    let slot: Int
}

/// Small synchronous generation registry for the UI and runtime write gates.
/// SQLite transactions must still re-check the tombstone/generation in the same
/// transaction; matching this map alone is not durable authorization.
final class SessionGenerationStore: @unchecked Sendable {
    static let shared = SessionGenerationStore()

    private let lock = NSLock()
    private var generations: [String: UInt64] = [:]

    private func storageKey(_ domain: SessionDomain, _ id: String) -> String {
        domain.rawValue + ":" + id
    }

    func current(domain: SessionDomain, id: String) -> SessionHandle {
        lock.lock()
        defer { lock.unlock() }
        let key = storageKey(domain, id)
        let generation = generations[key] ?? 1
        generations[key] = generation
        return SessionHandle(domain: domain, id: id, generation: generation)
    }

    /// Invalidates every previously issued handle before a mutation starts.
    @discardableResult
    func advance(domain: SessionDomain, id: String) -> SessionHandle {
        lock.lock()
        defer { lock.unlock() }
        let key = storageKey(domain, id)
        let previous = generations[key] ?? 0
        let next = previous == UInt64.max ? UInt64.max : previous + 1
        generations[key] = next
        return SessionHandle(domain: domain, id: id, generation: next)
    }

    func isCurrent(_ handle: SessionHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (generations[storageKey(handle.domain, handle.id)] ?? 1) == handle.generation
    }

    func remove(domain: SessionDomain, id: String) {
        lock.lock()
        generations.removeValue(forKey: storageKey(domain, id))
        lock.unlock()
    }
}

/// One immutable answer for the blank card, menu, settings, prompt injection,
/// tool schemas, execution and commit validation. `rawSessionMemory` is the
/// only writable session preference; burn suppression is a derived mask.
struct MemoryPolicySnapshot: Equatable, Sendable {
    enum DisabledReason: String, Equatable, Sendable {
        case policyNotLoaded
        case expired
        case helperSession
        case globalDisabled
        case sessionPreferenceDisabled
        case burnSuppression
    }

    enum Mode: Equatable, Sendable {
        case disabled(DisabledReason)
        case recallOnly
        case recallAndWrite
    }

    let mode: Mode
    let isEphemeral: Bool
    let isBurnEnabled: Bool
    let rawSessionMemory: Bool
    let globalMemoryEnabled: Bool
    let suppressMemoryForBurn: Bool
    let policyRevision: UInt64

    static let notLoaded = MemoryPolicySnapshot(
        mode: .disabled(.policyNotLoaded), isEphemeral: false, isBurnEnabled: false,
        rawSessionMemory: false, globalMemoryEnabled: false,
        suppressMemoryForBurn: false, policyRevision: 0
    )

    static func resolve(
        policyLoaded: Bool,
        expired: Bool,
        isHelper: Bool,
        globalMemoryEnabled: Bool,
        rawSessionMemory: Bool,
        isEphemeral: Bool,
        isBurnEnabled: Bool,
        suppressMemoryForBurn: Bool,
        policyRevision: UInt64,
        readOnly: Bool = false
    ) -> MemoryPolicySnapshot {
        let mode: Mode
        if !policyLoaded {
            mode = .disabled(.policyNotLoaded)
        } else if expired {
            mode = .disabled(.expired)
        } else if isHelper {
            mode = .disabled(.helperSession)
        } else if !globalMemoryEnabled {
            mode = .disabled(.globalDisabled)
        } else if !rawSessionMemory {
            mode = .disabled(.sessionPreferenceDisabled)
        } else if isBurnEnabled && suppressMemoryForBurn {
            mode = .disabled(.burnSuppression)
        } else if isEphemeral || readOnly {
            // The explicit opt-out only removes the burn mask. Ephemeral recall
            // remains read-only: nothing in this domain can become ordinary
            // long-term memory or leave through a persistent file edit.
            mode = .recallOnly
        } else {
            mode = .recallAndWrite
        }
        return MemoryPolicySnapshot(
            mode: mode, isEphemeral: isEphemeral, isBurnEnabled: isBurnEnabled,
            rawSessionMemory: rawSessionMemory, globalMemoryEnabled: globalMemoryEnabled,
            suppressMemoryForBurn: suppressMemoryForBurn, policyRevision: policyRevision
        )
    }

    var recallEnabled: Bool {
        switch mode {
        case .recallOnly, .recallAndWrite: return true
        case .disabled: return false
        }
    }

    /// Long-term memory, including ordinary daily logs, is persistent-only.
    var longTermWriteEnabled: Bool { mode == .recallAndWrite && !isEphemeral }

    /// The Pro privacy rule also closes shell/file edits and other generic
    /// routes that could rewrite persistent memory while the mask is active.
    var allowsPersistentMemoryEditing: Bool { longTermWriteEnabled && !(isBurnEnabled && isEphemeral) }

    /// Persona files remain independent for ordinary chats, but ephemeral chats
    /// use the built-in identity and do not read a possibly personal SOUL file.
    func allowsPersona(originalPolicy: Bool) -> Bool {
        originalPolicy && !isEphemeral
    }

    func allowsInjection(fileName: String, globalExcluded: Set<String>, sessionExcluded: Set<String>) -> Bool {
        recallEnabled && !globalExcluded.contains(fileName) && !sessionExcluded.contains(fileName)
    }

    /// The one-line disclosure shown only after the user explicitly disables
    /// "disable memory in these chats". No per-request confirmation or selector.
    var readOnlyDisclosure: String? {
        mode == .recallOnly ? "只参考已有记忆，不保存本次内容" : nil
    }
}

struct BurnPreferences: Equatable, Sendable {
    static let lastDurationKey = "r20.burn.lastDurationSeconds"
    static let enabledForNewKey = "r20.burn.enabledForNew"
    static let remindDayBeforeKey = "r20.burn.remindDayBefore"
    static let suppressMemoryKey = "r20.burn.suppressMemory"

    static let defaultDurationSeconds: TimeInterval = 30 * 60
    static let minimumDurationSeconds: TimeInterval = 60
    static let maximumDurationSeconds: TimeInterval = 365 * 24 * 60 * 60
    /// Product presets; custom finite positive durations are also accepted.
    static let presetDurations: [TimeInterval] = [300, 900, 1800, 3600, 86_400, 604_800]

    var lastDurationSeconds: TimeInterval = Self.defaultDurationSeconds
    var enabledForNew: Bool = false
    var remindDayBefore: Bool = true
    var suppressMemory: Bool = true

    static func validatedDuration(_ value: Double) -> TimeInterval? {
        guard value.isFinite, value >= minimumDurationSeconds, value <= maximumDurationSeconds else { return nil }
        return value
    }

    static func validatedDuration(_ value: Int) -> TimeInterval? {
        validatedDuration(Double(value))
    }

    static func load(from defaults: UserDefaults = .standard) -> BurnPreferences {
        var result = BurnPreferences()
        if let stored = defaults.object(forKey: lastDurationKey) as? NSNumber {
            if CFGetTypeID(stored) != CFBooleanGetTypeID(),
               let duration = validatedDuration(stored.doubleValue) {
                result.lastDurationSeconds = duration
            }
        }
        func storedBool(_ key: String, fallback: Bool) -> Bool {
            (defaults.object(forKey: key) as? Bool) ?? fallback
        }
        result.enabledForNew = storedBool(enabledForNewKey, fallback: false)
        result.remindDayBefore = storedBool(remindDayBeforeKey, fallback: true)
        result.suppressMemory = storedBool(suppressMemoryKey, fallback: true)
        return result
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(lastDurationSeconds, forKey: Self.lastDurationKey)
        defaults.set(enabledForNew, forKey: Self.enabledForNewKey)
        defaults.set(remindDayBefore, forKey: Self.remindDayBeforeKey)
        defaults.set(suppressMemory, forKey: Self.suppressMemoryKey)
    }

    /// Changes apply to future sessions only. Existing sessions carry a frozen
    /// duration and their own suppression choice.
    func defaultsForNewSession() -> BurnDefaults {
        BurnDefaults(
            durationSeconds: lastDurationSeconds, enabled: enabledForNew,
            remindDayBefore: remindDayBefore, suppressMemory: suppressMemory
        )
    }
}

struct BurnDefaults: Equatable, Sendable {
    var durationSeconds: TimeInterval
    var enabled: Bool
    var remindDayBefore: Bool
    var suppressMemory: Bool
}

enum BurnLifecycleState: String, Codable, Hashable, Sendable {
    case draft
    case running
    case idle
    case closing
    case purged
}

/// Durable, content-free lifecycle record for a root ephemeral conversation.
/// Ordinary databases and preferences never store this record.
struct BurnSessionRecord: Codable, Equatable, Sendable {
    let rootID: String
    var handle: SessionHandle
    var state: BurnLifecycleState
    var durationSeconds: TimeInterval
    var lastActivityAt: Date
    var idleSince: Date?
    var expiresAt: Date?
    var reminderEnabled: Bool
    var suppressMemory: Bool
    var rawMemoryPreference: Bool
    var policyRevision: UInt64
    var runID: String? = nil

    // Per-live-chat consent only. Do not encode it or let it overwrite the
    // ordinary chat preference (including on a draft mode round trip).
    var readOnlyRecallOverride: Bool? = nil
    private enum CodingKeys: String, CodingKey {
        case rootID, handle, state, durationSeconds, lastActivityAt, idleSince, expiresAt
        case reminderEnabled, suppressMemory, rawMemoryPreference, policyRevision, runID
    }

    func isExpired(at now: Date) -> Bool {
        state == .purged || state == .closing || expiresAt.map { now >= $0 } ?? false
    }

    /// A send at the exact deadline is rejected; it cannot revive the record.
    mutating func acceptSend(at now: Date) -> Bool {
        guard state == .draft || state == .idle, !isExpired(at: now),
              let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: now, durationSeconds: durationSeconds) else {
            return false
        }
        state = .running
        lastActivityAt = now
        idleSince = nil
        expiresAt = deadline
        return true
    }

    /// Only a committed turn terminal (completion, stop, unrecoverable error)
    /// extends the grace period. Scrolling, typing and streaming do not call it.
    mutating func settleIdle(at now: Date) {
        guard state == .running, !isExpired(at: now),
              let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: now, durationSeconds: durationSeconds) else { return }
        state = .idle
        lastActivityAt = now
        idleSince = now
        expiresAt = deadline
    }

    /// A separately selected duration for the active session is anchored at the
    /// existing idle start, not at the moment the setting was edited.
    mutating func changeDuration(seconds: TimeInterval, at now: Date) -> Bool {
        guard let valid = BurnPreferences.validatedDuration(seconds),
              state == .draft || state == .idle, !isExpired(at: now) else { return false }
        let anchor: Date
        if state == .idle, let idleSince {
            anchor = idleSince
        } else {
            anchor = now
        }
        guard let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: anchor, durationSeconds: valid) else { return false }
        durationSeconds = valid
        expiresAt = deadline
        if state == .draft { lastActivityAt = now }
        return true
    }

    /// Reconstructs an interrupted process without granting a fresh full TTL.
    mutating func recoverAfterRelaunch(at now: Date, observedClockWentBackward: Bool) {
        guard state == .running else { return }
        if observedClockWentBackward {
            state = .closing
            return
        }
        guard let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: lastActivityAt, durationSeconds: durationSeconds) else {
            state = .closing
            return
        }
        if now >= deadline {
            state = .idle
            expiresAt = deadline
        } else {
            // The process has no live run lease. Mark it idle at the last
            // committed activity so a later send is still bounded by its expiry.
            state = .idle
            idleSince = lastActivityAt
            expiresAt = deadline
        }
    }
}

enum BurnDeadlinePolicy {
    static let reminderLeadSeconds: TimeInterval = 24 * 60 * 60

    static func deadline(lastActivityAt: Date, durationSeconds: TimeInterval) -> Date? {
        guard let duration = BurnPreferences.validatedDuration(durationSeconds) else { return nil }
        let base = lastActivityAt.timeIntervalSinceReferenceDate
        guard base.isFinite else { return nil }
        let raw = base + duration
        guard raw.isFinite else { return nil }
        return Date(timeIntervalSinceReferenceDate: raw)
    }

    static func isExpired(expiresAt: Date?, at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    /// A duration of one day or less never produces an immediate reminder.
    static func reminderDate(expiresAt: Date, now: Date) -> Date? {
        let fire = expiresAt.addingTimeInterval(-reminderLeadSeconds)
        return fire > now ? fire : nil
    }

    static func remainingSeconds(expiresAt: Date?, at now: Date) -> TimeInterval {
        guard let expiresAt else { return 0 }
        return max(0, expiresAt.timeIntervalSince(now))
    }
}
