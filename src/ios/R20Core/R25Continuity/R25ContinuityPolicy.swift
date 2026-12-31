import Foundation

enum R25ContinuityPolicy {
    enum Scope: Hashable {
        case global
        case provider(instanceID: String)
        case model(entryID: String)
        case session(sessionID: String)
        fileprivate var key: String {
            switch self { case .global: return "global"; case .provider(let id): return "provider.\(id)"; case .model(let id): return "model.\(id)"; case .session(let id): return "session.\(id)" }
        }
    }
    enum Preference: String, CaseIterable { case quality, cost, balanced }
    struct Budget: Equatable {
        var tokenLimit: Int?
        var userRoundLimit: Int?
        var preference: Preference
        init(tokenLimit: Int? = nil, userRoundLimit: Int? = nil, preference: Preference = .balanced) {
            self.tokenLimit = Self.valid(tokenLimit, range: 1_024...100_000_000)
            self.userRoundLimit = Self.valid(userRoundLimit, range: 2...100_000)
            self.preference = preference
        }
        private static func valid(_ value: Int?, range: ClosedRange<Int>) -> Int? { guard let value, range.contains(value) else { return nil }; return value }
    }
    private static let prefix = "r25.continuity."
    private static func key(_ scope: Scope, _ field: String) -> String { prefix + scope.key + "." + field }
    static func read(_ scope: Scope, defaults: UserDefaults = .standard) -> Budget? {
        let tk = key(scope, "tokens"), rk = key(scope, "rounds"), pk = key(scope, "preference")
        guard defaults.object(forKey: tk) != nil || defaults.object(forKey: rk) != nil || defaults.object(forKey: pk) != nil else { return nil }
        let preference = defaults.string(forKey: pk).flatMap(Preference.init(rawValue:)) ?? .balanced
        return Budget(tokenLimit: defaults.object(forKey: tk) == nil ? nil : defaults.integer(forKey: tk),
                      userRoundLimit: defaults.object(forKey: rk) == nil ? nil : defaults.integer(forKey: rk), preference: preference)
    }
    static func write(_ value: Budget?, scope: Scope, defaults: UserDefaults = .standard) {
        let tk = key(scope, "tokens"), rk = key(scope, "rounds"), pk = key(scope, "preference")
        guard let value else { defaults.removeObject(forKey: tk); defaults.removeObject(forKey: rk); defaults.removeObject(forKey: pk); return }
        if let n = value.tokenLimit { defaults.set(n, forKey: tk) } else { defaults.removeObject(forKey: tk) }
        if let n = value.userRoundLimit { defaults.set(n, forKey: rk) } else { defaults.removeObject(forKey: rk) }
        defaults.set(value.preference.rawValue, forKey: pk)
    }
    static func resolve(sessionID: String?, entryID: String, providerID: String, defaults: UserDefaults = .standard) -> Budget? {
        let scopes: [Scope] = (sessionID.map { [Scope.session(sessionID: $0)] } ?? []) + [.model(entryID: entryID), .provider(instanceID: providerID), .global]
        for scope in scopes { if let value = read(scope, defaults: defaults) { return value } }
        return nil
    }
    static func triggerRatio(_ preference: Preference) -> Double {
        switch preference { case .cost: return 0.70; case .balanced: return 0.85; case .quality: return 0.95 }
    }
    static func shouldCompact(measuredTokens: Int, realUserRoundsAfterMarker: Int, budget: Budget?) -> Bool {
        guard let budget else { return false }
        if let limit = budget.tokenLimit, Double(measuredTokens) >= Double(limit) * triggerRatio(budget.preference) { return true }
        if let limit = budget.userRoundLimit, realUserRoundsAfterMarker + 1 >= limit { return true }
        return false
    }
    @MainActor static func realUserRoundsAfterMarker(_ history: [AgentMessage], marker: CompactMarker?) -> Int {
        let start: Int
        if let marker {
            if marker.version < 2, let firstKept = marker.firstKeptMessageId ?? marker.boundaryMessageId,
               let index = history.firstIndex(where: { $0.dbMessageId == firstKept }) {
                start = index
            } else if let anchor = marker.lastCompactedMessageId,
                      let index = history.lastIndex(where: { $0.dbMessageId == anchor }) {
                start = index + 1
            } else {
                // A missing/deleted anchor cannot establish how many turns are fresh.
                return 0
            }
        } else {
            start = 0
        }
        guard start < history.count else { return 0 }
        return history[start...].reduce(into: 0) { count, message in
            if AIChatViewModel.isRealUserText(message) { count += 1 }
        }
    }
}
