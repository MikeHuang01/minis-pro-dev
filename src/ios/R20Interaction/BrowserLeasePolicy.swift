import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// One elapsed-time domain for the registry. Dates are synthetic and must
/// not be persisted or compared with wall-clock dates.
struct BrowserLeaseClock: Sendable {
    let now: @Sendable () -> Date
    let sleep: @Sendable (UInt64) async throws -> Void

    static let live = BrowserLeaseClock(now: {
        #if canImport(Darwin)
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let seconds = Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1e9
        #else
        let seconds = ProcessInfo.processInfo.systemUptime
        #endif
        return Date(timeIntervalSinceReferenceDate: seconds)
    }, sleep: { try await Task.sleep(nanoseconds: $0) })

    func delayNanoseconds(until deadline: Date, from snapshot: Date) -> UInt64 {
        UInt64(ceil(min(max(0, deadline.timeIntervalSince(snapshot)), 24 * 3600) * 1e9))
    }
}

// R20 S08 · one reference-counted lifecycle for browser tabs.
//
// This file intentionally imports Foundation only. BrowserTabPool calls this
// object directly; the Windows/Linux checks and R20InteractionTests exercise
// the same code with a manual clock. A tab identity is (pool, tab, generation),
// so a callback carrying an old generation can never release its replacement.

struct BrowserLeaseTabKey: Hashable, Sendable {
    let poolID: String
    let tabID: Int
    let generation: UInt64
}

enum BrowserLeaseRole: String, Hashable, Sendable {
    case waiting
    case executing
    case visible
    case userTakeover
    case transfer
}

struct BrowserLeaseToken: Hashable, Sendable {
    let id: UInt64
    let tab: BrowserLeaseTabKey
    let role: BrowserLeaseRole
}

enum BrowserLeaseGrant: Equatable, Sendable {
    case granted(BrowserLeaseToken)
    /// The caller must return a recognisable, retryable busy result. It must
    /// not spin, preempt an active tab, or silently create an extra web view.
    case busy(retryAfter: TimeInterval)
    case unavailable
}

enum BrowserLeaseRelease: Equatable, Sendable {
    case released(graceUntil: Date?)
    case invalidated
    case noop
}

enum BrowserExpiryReason: String, Equatable, Sendable {
    case idleTTL
    case memoryPressure
}

struct BrowserIdleExpiry: Equatable, Sendable {
    let tab: BrowserLeaseTabKey
    let dueAt: Date
    let reason: BrowserExpiryReason
}

enum BrowserExpiryResult: Equatable, Sendable {
    case expired(BrowserIdleExpiry)
    /// The identity is gone or now belongs to another generation.
    case stale
    /// Same generation, but an action, visibility or grace still protects it.
    case protected
    case notDue
}

/// Reference-counted lease registry with a single, derived nearest deadline.
/// Only `.executing`/`.transfer` completions (or the drain they were waiting
/// for) arm the post-action grace. Merely starting and cancelling a waiter does
/// not invent an executing action.
final class BrowserLeasePolicy {
    static let defaultIdleTimeout: TimeInterval = 15 * 60
    static let defaultPostActionGrace: TimeInterval = 15
    static let minimumIdleTimeout: TimeInterval = 60
    static let maximumIdleTimeout: TimeInterval = 7 * 24 * 60 * 60
    static let defaultMaxWaitingPerTab = 8

    private struct TabState {
        var key: BrowserLeaseTabKey
        var active: [UInt64: BrowserLeaseRole] = [:]
        var aliases: [UInt64: BrowserLeaseToken] = [:]
        var graceDeadline: Date?
        var idleSince: Date
        var idleDeadline: Date
        /// Time the last executing/transfer action finished. Kept privately
        /// while other roles are still live; exposed as grace only when idle.
        var pendingGraceStart: Date?
    }

    let capacity: Int
    let postActionGrace: TimeInterval
    let maxWaitingPerTab: Int
    let queueRetryHint: TimeInterval
    private(set) var idleTimeout: TimeInterval
    private(set) var isMaintenancePaused = false
    private var tabs: [BrowserLeaseTabKey: TabState] = [:]
    private var nextTokenID: UInt64 = 0
    private var manualNow: Date?

    init(capacity: Int = 8,
         idleTimeout: TimeInterval = BrowserLeasePolicy.defaultIdleTimeout,
         postActionGrace: TimeInterval = BrowserLeasePolicy.defaultPostActionGrace,
         maxWaitingPerTab: Int = BrowserLeasePolicy.defaultMaxWaitingPerTab,
         queueRetryHint: TimeInterval = 1,
         now: Date? = nil) {
        self.manualNow = now
        self.capacity = max(1, capacity)
        self.idleTimeout = Self.validTimeout(idleTimeout) ?? Self.defaultIdleTimeout
        self.postActionGrace = postActionGrace.isFinite && postActionGrace >= 0
            ? postActionGrace : Self.defaultPostActionGrace
        self.maxWaitingPerTab = max(1, maxWaitingPerTab)
        self.queueRetryHint = queueRetryHint.isFinite && queueRetryHint > 0 ? queueRetryHint : 1
    }

    static func validTimeout(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds.isFinite, seconds >= minimumIdleTimeout, seconds <= maximumIdleTimeout else { return nil }
        return seconds
    }

    private static func adding(_ seconds: TimeInterval, to date: Date) -> Date? {
        guard seconds.isFinite, seconds >= 0, date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        let result = date.timeIntervalSinceReferenceDate + seconds
        guard result.isFinite else { return nil }
        return Date(timeIntervalSinceReferenceDate: result)
    }

    private func state(for key: BrowserLeaseTabKey) -> TabState? {
        guard let state = tabs[key], state.key == key else { return nil }
        return state
    }

    /// A token issued before setViewport/set_user_agent is a remappable alias
    /// of the same logical action on the replacement view. Tokens from a
    /// closed/recreated tab are not aliases and stay stale.
    private func state(for token: BrowserLeaseToken) -> TabState? {
        if let exact = state(for: token.tab) { return exact }
        return tabs.values.first {
            $0.key.poolID == token.tab.poolID && $0.key.tabID == token.tab.tabID
                && $0.aliases[token.id] != nil
        }
    }

    private func mintToken(for key: BrowserLeaseTabKey, role: BrowserLeaseRole) -> BrowserLeaseToken {
        nextTokenID &+= 1
        if nextTokenID == 0 { nextTokenID = 1 }
        return BrowserLeaseToken(id: nextTokenID, tab: key, role: role)
    }

    // MARK: Membership

    var totalTabs: Int { tabs.count }

    /// Pins this registry to a deterministic clock sample until advanced again.
    /// Production registries leave it unset and pass their live clock snapshot.
    func advanceClock(to now: Date) { manualNow = now }

    func contains(_ key: BrowserLeaseTabKey) -> Bool { state(for: key) != nil }

    /// Generation is allocated once per web view/cache entry. Closing or
    /// replacing a tab must allocate a new generation, never reuse both ids.
    @discardableResult
    func registerTab(poolID: String, tabID: Int, generation: UInt64, at now: Date) -> BrowserLeaseTabKey? {
        guard generation > 0, tabID >= 0, !poolID.isEmpty, tabs.count < capacity,
              let deadline = Self.adding(idleTimeout, to: now) else { return nil }
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard tabs[key] == nil else { return nil }
        tabs[key] = TabState(key: key, graceDeadline: nil, idleSince: now, idleDeadline: deadline)
        return key
    }

    /// Forget the exact entry. Old tokens and old-generation callbacks become
    /// harmless because the dictionary lookup includes the generation.
    @discardableResult
    func removeTab(poolID: String, tabID: Int, generation: UInt64) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard tabs.removeValue(forKey: key) != nil else { return false }
        return true
    }

    /// Used only when the owning pool is known to be gone.
    @discardableResult
    func removePool(_ poolID: String) -> [BrowserLeaseTabKey] {
        let removed = tabs.keys.filter { $0.poolID == poolID }
        for key in removed { tabs.removeValue(forKey: key) }
        return removed
    }

    // MARK: Leases

    /// Acquire a role before awaiting the per-tab serial slot when the role is
    /// `.waiting`. No role immediately changes a legacy/UI flag: callers derive
    /// `inUse` from this registry instead.
    func acquire(poolID: String, tabID: Int, generation: UInt64,
                 role: BrowserLeaseRole, at now: Date) -> BrowserLeaseGrant {
        if let manualNow, now != manualNow { return .unavailable }
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard var current = state(for: key) else { return .unavailable }
        if role == .transfer, current.active.values.contains(.transfer) {
            return .busy(retryAfter: queueRetryHint)
        }
        if role != .userTakeover && role != .visible && current.active.values.contains(.userTakeover) {
            return .busy(retryAfter: queueRetryHint)
        }
        // Visible and takeover are logically single per tab. Returning the
        // existing token makes repeated lifecycle notifications idempotent.
        if role == .visible || role == .userTakeover,
           let existingID = current.active.first(where: { $0.value == role })?.key {
            return .granted(BrowserLeaseToken(id: existingID, tab: key, role: role))
        }
        if role == .waiting,
           current.active.values.filter({ $0 == .waiting }).count >= maxWaitingPerTab {
            return .busy(retryAfter: queueRetryHint)
        }
        let token = mintToken(for: key, role: role)
        if current.active.isEmpty {
            if let deadline = Self.adding(idleTimeout, to: now) { current.idleDeadline = deadline }
        }
        // A live role itself is protection. Do not leave the old grace wakeup
        // UIs to run concurrently; the pending start is retained only to hand
        // off if a waiting action is cancelled before it ever executes.
        if let grace = current.graceDeadline, grace > now {
            current.pendingGraceStart = grace.addingTimeInterval(-postActionGrace)
        }
        current.graceDeadline = nil
        current.idleSince = now
        current.active[token.id] = role
        current.aliases[token.id] = token
        tabs[key] = current
        return .granted(token)
    }

    /// A view can be replaced in place (setViewport/set_user_agent) without a
    /// new numeric tab ID. Rotate the registry generation and preserve the
    /// logical roles, remapping *all* existing tokens. Callbacks from the old
    /// view still carry the old key and are stale; releasing the old token is
    /// a no-op and never releases the replacement's aliases.
    @discardableResult
    func rotateView(poolID: String, tabID: Int, at now: Date) -> BrowserLeaseTabKey? {
        // A replacement must rotate the NEWEST live generation for this numeric
        // tab. Earlier generations can remain as tombstones while capacity is
        // available; picking an arbitrary dictionary entry could collide with
        // the current generation and falsely refuse a valid rotation.
        guard let old = tabs.keys.filter({ $0.poolID == poolID && $0.tabID == tabID })
            .max(by: { $0.generation < $1.generation }),
              old.generation < UInt64.max,
              var current = tabs[old] else { return nil }
        let next = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: old.generation + 1)
        guard next != old, tabs[next] == nil else { return nil }
        current.key = next
        let oldIDs = Array(current.active.keys)
        let oldAliases = current.aliases
        var remap: [UInt64: UInt64] = [:]
        for id in oldIDs {
            let role = current.active.removeValue(forKey: id)!
            let fresh = mintToken(for: next, role: role)
            remap[id] = fresh.id
            current.active[fresh.id] = role
            current.aliases[fresh.id] = fresh
        }
        for (aliasID, target) in oldAliases {
            if let mapped = remap[target.id] {
                current.aliases[aliasID] = BrowserLeaseToken(id: mapped, tab: next, role: target.role)
            }
        }
        tabs.removeValue(forKey: old)
        tabs[next] = current
        return next
    }

    /// Only a still-waiting token can be promoted. Deferred A→B work keeps its
    /// waiting count until promotion, so finishing A never opens a grace gap.
    func promoteToExecuting(_ token: BrowserLeaseToken, at now: Date) -> BrowserLeaseToken? {
        if let manualNow, now != manualNow { return nil }
        guard token.role == .waiting, let found = state(for: token) else { return nil }
        let currentKey = found.key
        var current = found
        guard
              let alias = current.aliases[token.id] ?? Optional(token),
              alias.tab == current.key, current.active[alias.id] == .waiting,
              !current.active.values.contains(.userTakeover) else { return nil }
        current.active.removeValue(forKey: alias.id)
        // Every alias of the same logical waiting action follows it into the
        // executing role. In particular a token issued before setViewport can
        // still release the action it started after that action is promoted.
        let aliasIDs = current.aliases.compactMap { key, target in
            target.id == alias.id ? key : nil
        } + [alias.id, token.id]
        let promoted = mintToken(for: current.key, role: .executing)
        current.active[promoted.id] = .executing
        current.aliases.removeValue(forKey: alias.id)
        for aliasID in aliasIDs {
            current.aliases[aliasID] = promoted
        }
        current.aliases[promoted.id] = promoted
        // This newly-started execution supersedes the previous completion.
        current.pendingGraceStart = nil
        current.graceDeadline = nil
        current.idleSince = now
        tabs[currentKey] = current
        return promoted
    }

    /// Idempotent, and checked against the complete token (generation, role and
    /// unique id). A stale callback cannot release the next holder of the same
    /// numeric tab id.
    @discardableResult
    func release(_ token: BrowserLeaseToken, at now: Date) -> BrowserLeaseRelease {
        if let manualNow, now != manualNow { return .invalidated }
        guard let found = state(for: token) else {
            // A token pointing at a previous generation with no alias belongs
            // to a view that is already gone.
            return state(for: token.tab) == nil && tabs.values.contains(where: {
                $0.key.poolID == token.tab.poolID && $0.key.tabID == token.tab.tabID
            }) ? .noop : .invalidated
        }
        let currentKey = found.key
        var current = found
        guard let alias = current.aliases[token.id] ?? Optional(token),
              alias.tab == current.key else { return .invalidated }
        guard let activeRole = current.active[alias.id] else { return .invalidated }
        // A token already used to release is removed from `aliases`; keep the
        // remapped tokens alive through view replacement and promotion only.
        current.active.removeValue(forKey: alias.id)
        current.aliases.removeValue(forKey: alias.id)
        current.aliases.removeValue(forKey: token.id)
        let wasWaiting = activeRole == .waiting
        if !wasWaiting, activeRole == .executing || activeRole == .transfer {
            // Record when real work finished, but never reset grace to the end
            // of the last waiter. If a waiter was queued, its own execution
            // will replace this pending start when it completes.
            current.pendingGraceStart = now
        }
        if current.active.isEmpty {
            current.idleSince = now
            if let deadline = Self.adding(idleTimeout, to: now) { current.idleDeadline = deadline }
            if let finishedAt = current.pendingGraceStart, postActionGrace > 0 {
                current.pendingGraceStart = nil
                if let candidate = Self.adding(postActionGrace, to: finishedAt), candidate > now {
                    current.graceDeadline = candidate
                } else {
                    current.graceDeadline = nil
                }
            } else if current.pendingGraceStart != nil {
                current.pendingGraceStart = nil
                current.graceDeadline = nil
            }
            // Visible/takeover release with no earlier executing action has no
            // grace; an existing earlier grace keeps its original start time.
            let grace = current.graceDeadline
            tabs[currentKey] = current
            return .released(graceUntil: grace)
        }
        tabs[currentKey] = current
        return .released(graceUntil: nil)
    }

    func hasActiveLease(poolID: String, tabID: Int, generation: UInt64) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        return !(state(for: key)?.active.isEmpty ?? true)
    }

    func hasRole(_ role: BrowserLeaseRole, poolID: String, tabID: Int, generation: UInt64, at now: Date) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard let current = state(for: key) else { return false }
        return current.active.values.contains(role)
    }

    func activeRoles(poolID: String, tabID: Int, generation: UInt64) -> [BrowserLeaseRole] {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard let current = state(for: key) else { return [] }
        return current.active.values.sorted { $0.rawValue < $1.rawValue }
    }

    func graceDeadline(poolID: String, tabID: Int, generation: UInt64) -> Date? {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        return state(for: key)?.graceDeadline
    }

    func idleDeadline(poolID: String, tabID: Int, generation: UInt64) -> Date? {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        return state(for: key)?.idleDeadline
    }

    /// Real UI input (submitting the address bar, back/forward/reload) is an
    /// idle-clock interaction, not a synthetic lease. It cannot shorten a
    /// running action's protection or make a visible tab reclaimable.
    @discardableResult
    func noteUserActivity(poolID: String, tabID: Int, generation: UInt64, at now: Date) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard var current = state(for: key), current.active.isEmpty,
              let deadline = Self.adding(idleTimeout, to: now) else { return false }
        current.idleSince = now
        current.idleDeadline = deadline
        tabs[key] = current
        return true
    }

    private func hasUnexpiredGrace(_ current: TabState, at now: Date) -> Bool {
        guard let grace = current.graceDeadline else { return false }
        return now < grace
    }

    /// Existing BrowserTabPool.inUse semantics: driving agent work or its grace
    /// window. Reading visibility and takeover are protective roles but do not
    /// mean the agent is still driving the tab.
    func isAgentInUse(poolID: String, tabID: Int, generation: UInt64, at now: Date) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard let current = state(for: key) else { return false }
        if current.active.values.contains(where: {
            $0 == .waiting || $0 == .executing || $0 == .transfer || $0 == .userTakeover
        }) {
            return true
        }
        return hasUnexpiredGrace(current, at: now)
    }

    func isProtected(poolID: String, tabID: Int, generation: UInt64, at now: Date) -> Bool {
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard let current = state(for: key) else { return false }
        return !current.active.isEmpty || hasUnexpiredGrace(current, at: now)
    }

    // MARK: Settings, maintenance and expiry

    /// Re-anchors every currently idle tab at its own idleSince, not at the
    /// moment Settings was changed. Active/visible/takeover tabs get their new
    /// TTL when the final lease releases.
    @discardableResult
    func setIdleTimeout(_ seconds: TimeInterval) -> Bool {
        guard let valid = Self.validTimeout(seconds) else { return false }
        idleTimeout = valid
        for (key, var current) in tabs where current.active.isEmpty {
            if let deadline = Self.adding(valid, to: current.idleSince) { current.idleDeadline = deadline }
            tabs[key] = current
        }
        return true
    }

    /// Backgrounding cancels pure-maintenance wakeups. It never drops a lease,
    /// rewrites a deadline, or evicts a visible tab.
    func pauseMaintenance() {
        isMaintenancePaused = true
    }

    /// Foreground does not trust a deadline that fell while suspended. It
    /// returns the candidates that are *still* eligible now; the caller must
    /// pass each back through `expireIfDue` before destroying its web view.
    @discardableResult
    func resumeMaintenance(at now: Date) -> [BrowserIdleExpiry] {
        isMaintenancePaused = false
        return idleCandidates(at: now, reason: .idleTTL, ignoreTTL: false)
    }

    /// Earliest instant at which an unprotected tab can actually be reclaimed.
    /// Grace that ends before the TTL needs no pure-maintenance wakeup.
    func nextIdleDeadline(at now: Date) -> Date? {
        guard !isMaintenancePaused else { return nil }
        var earliest: Date?
        for current in tabs.values where current.active.isEmpty {
            var due = max(current.idleDeadline, current.graceDeadline ?? .distantPast)
            if due < now { due = now }
            if earliest == nil || due < earliest! { earliest = due }
        }
        return earliest
    }

    /// Nearest time a pure-maintenance pass has useful work: either a grace
    /// flag needs refreshing or an idle tab becomes eligible. Backgrounding
    /// removes this wakeup; foreground recomputes from the real registry.
    func nextMaintenanceDeadline(at now: Date) -> Date? {
        guard !isMaintenancePaused else { return nil }
        var earliest: Date?
        for current in tabs.values where current.active.isEmpty {
            var due = current.idleDeadline
            // If TTL falls during grace, a wake at TTL has no useful work and
            // would repeatedly rearm a zero-delay timer until grace ends.
            if let grace = current.graceDeadline, grace > now { due = grace }
            if due < now { due = now }
            if earliest == nil || due < earliest! { earliest = due }
        }
        return earliest
    }

    private func idleCandidates(at now: Date, reason: BrowserExpiryReason,
                                ignoreTTL: Bool) -> [BrowserIdleExpiry] {
        var result: [BrowserIdleExpiry] = []
        for current in tabs.values where canEvict(current, at: now, ignoreTTL: ignoreTTL) {
            let due = max(current.idleDeadline, current.graceDeadline ?? .distantPast)
            result.append(BrowserIdleExpiry(tab: current.key, dueAt: due, reason: reason))
        }
        return result.sorted {
            if $0.dueAt != $1.dueAt { return $0.dueAt < $1.dueAt }
            if $0.tab.poolID != $1.tab.poolID { return $0.tab.poolID < $1.tab.poolID }
            return $0.tab.tabID < $1.tab.tabID
        }
    }

    private func canEvict(_ current: TabState, at now: Date, ignoreTTL: Bool) -> Bool {
        guard current.active.isEmpty, !hasUnexpiredGrace(current, at: now) else { return false }
        return ignoreTTL || now >= current.idleDeadline
    }

    func idleCandidates(at now: Date) -> [BrowserIdleExpiry] {
        idleCandidates(at: now, reason: .idleTTL, ignoreTTL: false)
    }

    func memoryPressureCandidates(at now: Date) -> [BrowserIdleExpiry] {
        idleCandidates(at: now, reason: .memoryPressure, ignoreTTL: true)
    }

    /// The callback-side guard. It checks the complete identity first and then
    /// the live leases, visibility and grace; only then is state removed.
    func expireIfDue(poolID: String, tabID: Int, generation: UInt64, at now: Date,
                     reason: BrowserExpiryReason = .idleTTL) -> BrowserExpiryResult {
        if let manualNow, now != manualNow { return .notDue }
        let key = BrowserLeaseTabKey(poolID: poolID, tabID: tabID, generation: generation)
        guard let current = state(for: key) else { return .stale }
        let ignoreTTL = reason == .memoryPressure
        guard current.active.isEmpty, !hasUnexpiredGrace(current, at: now) else { return .protected }
        if !ignoreTTL, now < current.idleDeadline { return .notDue }
        let due = max(current.idleDeadline, current.graceDeadline ?? .distantPast)
        tabs.removeValue(forKey: key)
        return .expired(BrowserIdleExpiry(tab: key, dueAt: due, reason: reason))
    }

    /// Capacity admission never chooses a waiting, executing, visible,
    /// takeover or transferring tab. Grace is a protected agent hand-off too;
    /// if every candidate is in grace, admission is retryable busy, not a
    /// reason to break the next action.
    func evictionVictim(for requesterPoolID: String, at now: Date) -> BrowserIdleExpiry? {
        let candidates = tabs.values.filter {
            $0.key.poolID != requesterPoolID && canEvict($0, at: now, ignoreTTL: true)
        }.sorted {
            if $0.idleDeadline != $1.idleDeadline { return $0.idleDeadline < $1.idleDeadline }
            if $0.key.poolID != $1.key.poolID { return $0.key.poolID < $1.key.poolID }
            return $0.key.tabID < $1.key.tabID
        }
        guard let chosen = candidates.first else { return nil }
        return BrowserIdleExpiry(tab: chosen.key,
                                 dueAt: max(chosen.idleDeadline, chosen.graceDeadline ?? .distantPast),
                                 reason: .memoryPressure)
    }

    /// An idle tab chosen for capacity is still required to be a separate
    /// visible-grace object. This predicate is what the registry checks before
    /// issuing a new WebView, so saturation is a retryable busy result rather
    /// than a larger global footprint.
    func hasRoomForNewTab(at now: Date) -> Bool {
        tabs.count < capacity
    }
}
