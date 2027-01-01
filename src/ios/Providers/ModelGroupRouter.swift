import Foundation
import os.log

private let logger = AppLogger(category: "ModelGroupRouter")

/// Session-independent health for a group member, never persisted or synced.
/// Two consecutive exhausted sends defer a member for a minute. Recovery uses
/// the next real request; no timer, paid background probe or extra network call.
struct GroupRouteHealth {
    private struct Key: Hashable { let group: String; let entry: String }
    private struct Failure { let at: TimeInterval; let count: Int }
    private var failures: [Key: Failure] = [:]

    mutating func failed(_ group: String, _ entry: String, now: TimeInterval) {
        let key = Key(group: group, entry: entry)
        let previous = failures[key].flatMap { now - $0.at < 300 ? $0.count : nil } ?? 0
        if failures.count >= 512, failures[key] == nil,
           let oldest = failures.min(by: { $0.value.at < $1.value.at })?.key {
            failures.removeValue(forKey: oldest)
        }
        failures[key] = Failure(at: now, count: min(2, previous + 1))
    }

    mutating func succeeded(_ group: String, _ entry: String) {
        failures.removeValue(forKey: Key(group: group, entry: entry))
    }

    func cooling(_ group: String, _ entry: String, now: TimeInterval) -> Bool {
        guard let failure = failures[Key(group: group, entry: entry)] else { return false }
        return failure.count >= 2 && now - failure.at < 60
    }

    func recovered(_ group: String, _ entry: String, now: TimeInterval) -> Bool {
        guard let failure = failures[Key(group: group, entry: entry)] else { return false }
        return failure.count >= 2 && now - failure.at >= 60
    }
}

/// Resolves which ModelEntry to use from a ModelGroup based on the routing strategy.
@MainActor
enum ModelGroupRouter {
    private static var health = GroupRouteHealth()

    static func failed(group: ModelGroup, entry: String) {
        guard group.memberEntryIds.count > 1, group.memberEntryIds.contains(entry) else { return }
        health.failed(group.id, entry, now: ProcessInfo.processInfo.systemUptime)
    }

    static func succeeded(group: String?, entry: String?) {
        if let group, let entry { health.succeeded(group, entry) }
    }

    static func reconsider(group: ModelGroup, current: String, store: ProviderConfigStore,
                           sessionId: String? = nil, poolInventory: [R25Region: Set<String>]? = nil) -> String? {
        guard group.memberEntryIds.count > 1, let index = group.memberEntryIds.firstIndex(of: current) else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let available = Set(availableEntryIds(group: group, store: store, sessionId: sessionId,
                                              poolInventory: poolInventory))
        if !available.contains(current) || health.cooling(group.id, current, now: now) {
            return nextFallback(group: group, currentEntryId: current, store: store,
                                sessionId: sessionId, poolInventory: poolInventory)
        }
        // Only priority groups switch back. Preserve load-balanced sessions
        // and explicit direct-entry bindings. Don't probe disabled members.
        guard group.strategy == .fallback else { return nil }
        return group.memberEntryIds.prefix(index).first { id in
            available.contains(id) && health.recovered(group.id, id, now: now)
        }
    }

    /// Resolve the initial model entry for a session from a group.
    /// - Parameters:
    ///   - group: The model group to resolve from.
    ///   - sessionId: Used for deterministic load-balance hashing.
    ///   - store: The provider config store to look up entries.
    /// - Returns: The resolved ModelEntry id, or nil if no enabled member is available.
    static func resolve(group: ModelGroup, sessionId: String, store: ProviderConfigStore,
                        poolInventory: [R25Region: Set<String>]? = nil) -> String? {
        let available = availableEntryIds(group: group, store: store, sessionId: sessionId, poolInventory: poolInventory)
        logger.info("🔀ROUTE resolve group=\(group.name) strategy=\(group.strategy.rawValue) members=\(group.memberEntryIds) available=\(available)")
        guard !available.isEmpty else {
            logger.warning("🔀ROUTE resolve: no available entries")
            return nil
        }

        let now = ProcessInfo.processInfo.systemUptime
        let healthy = available.filter { !health.cooling(group.id, $0, now: now) }
        if !healthy.isEmpty && healthy.count < available.count {
            return group.strategy == .fallback ? healthy.first : healthy[Int(sessionId.hashValue.magnitude % UInt(healthy.count))]
        }
        switch group.strategy {
        case .fallback:
            logger.info("🔀ROUTE resolve fallback → \(available.first!)")
            return available.first

        case .loadBalance:
            let index = sessionId.hashValue == Int.min ? 0 : abs(sessionId.hashValue) % available.count
            logger.info("🔀ROUTE resolve loadBalance index=\(index) → \(available[index])")
            return available[index]
        }
    }

    /// Get the next fallback entry after the current one failed.
    /// Cycles forward from the current entry, wrapping around to entries before it,
    /// so that one full round of all available entries is attempted per reasoning turn.
    /// Returns nil if no more fallbacks are available.
    static func nextFallback(
        group: ModelGroup,
        currentEntryId: String,
        store: ProviderConfigStore,
        excluding tried: Set<String> = [],
        sessionId: String? = nil,
        poolInventory: [R25Region: Set<String>]? = nil
    ) -> String? {
        let available = availableEntryIds(group: group, store: store, sessionId: sessionId, poolInventory: poolInventory)
        let now = ProcessInfo.processInfo.systemUptime
        let candidates = available.filter { !tried.contains($0) && $0 != currentEntryId }
        let selectable = candidates.filter { !health.cooling(group.id, $0, now: now) }
        let allowed = Set(selectable.isEmpty ? candidates : selectable)
        logger.info("🔀ROUTE nextFallback current=\(currentEntryId) available=\(available)")
        guard let currentIdx = available.firstIndex(of: currentEntryId) else {
            // Current entry not found in available list — try first available
            logger.warning("🔀ROUTE nextFallback: current entry not in available list, falling back to first=\(available.first ?? "nil")")
            return available.first(where: { allowed.contains($0) })
        }

        // Try remaining entries after current, then wrap around to entries before current.
        // This ensures each reasoning turn can cycle through all providers exactly once.
        let remaining = available[(currentIdx + 1)...]
        if let next = remaining.first(where: { allowed.contains($0) }) {
            logger.info("🔀ROUTE nextFallback: currentIdx=\(currentIdx) → next=\(next)")
            return next
        }

        let before = available[..<currentIdx]
        if let wrapped = before.first(where: { allowed.contains($0) }) {
            logger.info("🔀ROUTE nextFallback: wrap-around → \(wrapped)")
            return wrapped
        }

        logger.info("🔀ROUTE nextFallback: no more entries (single entry group)")
        return nil
    }

    /// Returns group members that were filtered out (unavailable) with reasons.
    static func unavailableMembers(
        group: ModelGroup, store: ProviderConfigStore, sessionId: String? = nil,
        poolInventory: [R25Region: Set<String>]? = nil
    ) -> [(model: String, instance: String, reason: String)] {
        var result: [(model: String, instance: String, reason: String)] = []
        for entryId in group.memberEntryIds {
            guard let entry = store.entry(for: entryId) else { continue }
            guard let inst = store.instance(for: entry.providerInstanceId) else { continue }
            let label = inst.label
            if entry.isHidden {
                result.append((model: entry.model.displayName, instance: label, reason: AppLocalized("Hidden")))
            } else if !inst.isEnabled {
                result.append((model: entry.model.displayName, instance: label, reason: AppLocalized("Disabled")))
            } else if let reason = credentialFailure(entry: entry, instance: inst, sessionId: sessionId,
                                                     poolInventory: poolInventory) {
                result.append((model: entry.model.displayName, instance: label, reason: reason))
            }
        }
        return result
    }

    // MARK: - Private

    /// Filter group members to those that are enabled, whose provider instance
    /// is enabled, AND whose instance has a usable credential. The credential
    /// gate is what stops a no-token OAuth instance — common after iCloud
    /// sync brings the instance metadata across without bringing its
    /// per-device OAuth tokens — from winning the fallback race and producing
    /// a 403 `OAuth authentication is currently not allowed for this
    /// organization`. The factory would still build a provider for it, but
    /// the request would fail immediately and waste a fallback slot.
    private static func availableEntryIds(group: ModelGroup, store: ProviderConfigStore, sessionId: String?,
                                          poolInventory: [R25Region: Set<String>]?) -> [String] {
        group.memberEntryIds.filter { entryId in
            guard let entry = store.entry(for: entryId) else {
                logger.warning("🔀ROUTE filter: entry \(entryId) not found in store")
                return false
            }
            guard !entry.isHidden else {
                logger.info("🔀ROUTE filter: entry \(entryId) is hidden")
                return false
            }
            guard let instance = store.instance(for: entry.providerInstanceId) else {
                logger.warning("🔀ROUTE filter: instance \(entry.providerInstanceId) not found for entry \(entryId)")
                return false
            }
            guard instance.isEnabled else {
                logger.info("🔀ROUTE filter: instance \(instance.label) (\(instance.id)) disabled for entry \(entryId)")
                return false
            }
            return credentialFailure(entry: entry, instance: instance, sessionId: sessionId,
                                     poolInventory: poolInventory) == nil
        }
    }

    private static func credentialFailure(entry: ModelEntry, instance: ProviderInstance, sessionId: String?,
                                          poolInventory: [R25Region: Set<String>]?) -> String? {
        if let region = R26Pool.region(instance.id) {
            let localIDs = poolInventory.map { $0[region] ?? [] }
            return R26Pool.eligibilityFailure(region, modelID: entry.model.id, sessionID: sessionId,
                                              localIDs: localIDs)?.errorDescription
        }
        return instance.hasAnyCredential ? nil : AppLocalized("Not logged in")
    }
}
