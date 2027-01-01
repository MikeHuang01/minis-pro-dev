import Foundation

enum R25ContinuityPolicy {
    enum Scope: Hashable {
        case global
        case provider(instanceID: String)
        case model(entryID: String)
        case session(sessionID: String)

        fileprivate var key: String {
            switch self {
            case .global: return "global"
            case .provider(let id): return "provider.\(id)"
            case .model(let id): return "model.\(id)"
            case .session(let id): return "session.\(id)"
            }
        }
    }

    enum Preference: String, CaseIterable { case quality, cost, balanced }
    enum CountBasis: Hashable { case userRounds, estimatedModelRequests }
    static let tokenRange = 1_024...100_000_000
    static let countRange = 2...100_000

    struct Budget: Equatable {
        let tokenLimit: Int?
        let userRoundLimit: Int?
        let estimatedModelRequestLimit: Int?
        let preference: Preference

        init(tokenLimit: Int? = nil, userRoundLimit: Int? = nil, estimatedModelRequestLimit: Int? = nil,
             preference: Preference = .balanced) {
            self.tokenLimit = tokenLimit.flatMap { R25ContinuityPolicy.tokenRange.contains($0) ? $0 : nil }
            let range = R25ContinuityPolicy.countRange
            let rounds = userRoundLimit.flatMap { range.contains($0) ? $0 : nil }
            self.userRoundLimit = rounds
            // An old rounds value always retains its meaning, even if both keys exist.
            self.estimatedModelRequestLimit = rounds == nil
                ? estimatedModelRequestLimit.flatMap { range.contains($0) ? $0 : nil } : nil
            self.preference = preference
        }

        var countBasis: CountBasis { estimatedModelRequestLimit == nil ? .userRounds : .estimatedModelRequests }
        var countLimit: Int? { userRoundLimit ?? estimatedModelRequestLimit }
        var isOff: Bool { tokenLimit == nil && countLimit == nil }
    }

    /// A blank field is unset, not a suggested limit. Invalid nonempty fields block saving.
    struct CustomDraft {
        var countBasis: CountBasis = .userRounds
        var count = ""
        var tokens = ""
        var preference: Preference = .balanced

        init(budget: Budget? = nil) {
            guard let budget else { return }
            countBasis = budget.countBasis
            count = budget.countLimit.map { String($0) } ?? ""
            tokens = budget.tokenLimit.map { String($0) } ?? ""
            preference = budget.preference
        }

        var budget: Budget? {
            let count = self.count.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = self.tokens.trimmingCharacters(in: .whitespacesAndNewlines)
            let countValue = Int(count), tokenValue = Int(tokens)
            guard countValue != nil || tokenValue != nil,
                  count.isEmpty || countValue.map(R25ContinuityPolicy.countRange.contains) == true,
                  tokens.isEmpty || tokenValue.map(R25ContinuityPolicy.tokenRange.contains) == true else { return nil }
            return Budget(tokenLimit: tokenValue,
                          userRoundLimit: countBasis == .userRounds ? countValue : nil,
                          estimatedModelRequestLimit: countBasis == .estimatedModelRequests ? countValue : nil,
                          preference: preference)
        }
    }

    struct Resolution: Equatable {
        let scope: Scope
        let budget: Budget
    }

    private static let prefix = "r25.continuity."
    private static func key(_ scope: Scope, _ field: String) -> String { prefix + scope.key + "." + field }

    /// Index only explicitly configured model rows when opening the settings list.
    static func configuredModels(defaults: UserDefaults = .standard) -> Set<String> {
        let start = prefix + "model."
        let fields: Set<String> = ["tokens", "rounds", "estimatedRequests", "preference"]
        return Set(defaults.dictionaryRepresentation().keys.compactMap { name -> String? in
            guard name.hasPrefix(start), let split = name.lastIndex(of: "."),
                  fields.contains(String(name[name.index(after: split)...])) else { return nil }
            let id = name[..<split].dropFirst(start.count)
            return id.isEmpty ? nil : String(id)
        })
    }

    static func read(_ scope: Scope, defaults: UserDefaults = .standard) -> Budget? {
        let tokens = key(scope, "tokens"), rounds = key(scope, "rounds")
        let requests = key(scope, "estimatedRequests"), preference = key(scope, "preference")
        guard defaults.object(forKey: preference) != nil || defaults.object(forKey: tokens) != nil
                || defaults.object(forKey: rounds) != nil || defaults.object(forKey: requests) != nil else { return nil }
        return Budget(tokenLimit: defaults.integer(forKey: tokens), userRoundLimit: defaults.integer(forKey: rounds),
                      estimatedModelRequestLimit: defaults.integer(forKey: requests),
                      preference: defaults.string(forKey: preference).flatMap(Preference.init(rawValue:)) ?? .balanced)
    }

    static func write(_ value: Budget?, scope: Scope, defaults: UserDefaults = .standard) {
        func store(_ number: Int?, field: String) {
            let storageKey = key(scope, field)
            if let number { defaults.set(number, forKey: storageKey) } else { defaults.removeObject(forKey: storageKey) }
        }
        store(value?.tokenLimit, field: "tokens")
        store(value?.userRoundLimit, field: "rounds")
        store(value?.estimatedModelRequestLimit, field: "estimatedRequests")
        let preference = key(scope, "preference")
        if let value { defaults.set(value.preference.rawValue, forKey: preference) }
        else { defaults.removeObject(forKey: preference) }
    }

    /// Update only the explicit user-round limit, preserving token and preference rules.
    static func writeUserRoundLimit(_ limit: Int?, scope: Scope, defaults: UserDefaults = .standard) {
        let storageKey = key(scope, "rounds")
        if let limit, countRange.contains(limit) { defaults.set(limit, forKey: storageKey) }
        else { defaults.removeObject(forKey: storageKey) }
    }

    /// Remove only cleanup rules and limit detection, including rules for no-longer-listed scopes.
    static func resetSettings(defaults: UserDefaults = .standard) {
        let scopes = ["provider.", "model.", "session."]
        let fields = ["tokens", "rounds", "estimatedRequests", "preference"]
        let globalKeys = fields.map { key(.global, $0) }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let rule = key.dropFirst(prefix.count)
            if globalKeys.contains(key) ||
                (scopes.contains(where: { rule.hasPrefix($0) }) && fields.contains(where: { rule.hasSuffix("." + $0) })) {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.removeObject(forKey: R25LimitHint.detectionKey)
    }

    /// `replacing` previews a pending edit without writing it; a nil budget previews inheritance.
    static func effective(sessionID: String? = nil, entryID: String? = nil, providerID: String? = nil,
                          replacing: (scope: Scope, budget: Budget?)? = nil,
                          defaults: UserDefaults = .standard) -> Resolution? {
        let scopes: [Scope?] = [sessionID.map { .session(sessionID: $0) }, entryID.map { .model(entryID: $0) },
                                providerID.map { .provider(instanceID: $0) }, .global]
        for case let scope? in scopes {
            let budget = replacing?.scope == scope ? replacing?.budget : read(scope, defaults: defaults)
            if let budget { return Resolution(scope: scope, budget: budget) }
        }
        return nil
    }

    // Keep the legacy limit-hint caller on the same resolution path.
    static func resolve(sessionID: String?, entryID: String, providerID: String, defaults: UserDefaults = .standard) -> Budget? {
        effective(sessionID: sessionID, entryID: entryID, providerID: providerID, defaults: defaults)?.budget
    }

    static func allowsEarlyCompaction(isPrivate: Bool, isHelper: Bool, isShortcut: Bool, isReadOnly: Bool) -> Bool {
        !isPrivate && !isHelper && !isShortcut && !isReadOnly
    }

    static func triggerRatio(_ preference: Preference) -> Double {
        switch preference { case .cost: return 0.70; case .balanced: return 0.85; case .quality: return 0.95 }
    }

    /// Explicit model round limits leave headroom for a compact-and-send.
    /// Legacy request-count and token policies keep their existing thresholds.
    static func userRoundTrigger(_ limit: Int) -> Int? {
        guard countRange.contains(limit) else { return nil }
        return max(1, Int(floor(Double(limit) * 0.90)))
    }

    /// The trigger includes the just-persisted user input. Retain up to three
    /// complete recent turns before it and leave headroom on larger budgets.
    static func checkpointWindow(_ limit: Int) -> (trigger: Int, retained: Int)? {
        guard let trigger = userRoundTrigger(limit) else { return nil }
        let retained = min(4, limit)
        return (max(retained + 1, trigger + 1), retained)
    }

    static func shouldCompactForSize(measuredTokens: @autoclosure () -> Int,
                                     estimatedModelRequestsAfterMarker: @autoclosure () -> Int, budget: Budget?) -> Bool {
        guard let budget else { return false }
        if let limit = budget.tokenLimit, Double(measuredTokens()) >= Double(limit) * triggerRatio(budget.preference) { return true }
        if let limit = budget.estimatedModelRequestLimit, estimatedModelRequestsAfterMarker() >= limit { return true }
        return false
    }

    static func shouldCompact(measuredTokens: @autoclosure () -> Int,
                              realUserRoundsAfterMarker: @autoclosure () -> Int,
                              estimatedModelRequestsAfterMarker: @autoclosure () -> Int = 0,
                              budget: Budget?) -> Bool {
        if shouldCompactForSize(measuredTokens: measuredTokens(),
                                estimatedModelRequestsAfterMarker: estimatedModelRequestsAfterMarker(), budget: budget) { return true }
        guard let limit = budget?.userRoundLimit, let trigger = userRoundTrigger(limit) else { return false }
        return realUserRoundsAfterMarker() >= trigger
    }

    // A relay can reject a long list of tiny messages even when its token
    // window is mostly empty. Keep enough turns for the native warm-up tail.
    static func worthSummarizing(tokenGain: Int, budget: Budget, rounds: @autoclosure () -> Int) -> Bool {
        if tokenGain > 0 { return true }
        guard let limit = budget.userRoundLimit, let trigger = userRoundTrigger(limit) else { return false }
        return rounds() >= max(6, trigger)
    }

    private static func startAfterMarker(_ history: [AgentMessage], marker: CompactMarker?) -> Int? {
        guard let marker else { return 0 }
        if marker.version < 2, let firstKept = marker.firstKeptMessageId ?? marker.boundaryMessageId,
           let index = history.firstIndex(where: { $0.dbMessageId == firstKept }) { return index }
        if let anchor = marker.lastCompactedMessageId,
           let index = history.lastIndex(where: { $0.dbMessageId == anchor }) { return index + 1 }
        // A missing/deleted anchor cannot establish how many fresh rows exist.
        return nil
    }

    private static func countAfterMarker(_ history: [AgentMessage], marker: CompactMarker?, limit: Int,
                                         matching: (AgentMessage) -> Bool) -> Int {
        guard limit > 0, let start = startAfterMarker(history, marker: marker) else { return 0 }
        var count = 0
        for message in history[start...] where matching(message) {
            count += 1
            if count == limit { break }
        }
        return count
    }

    @MainActor static func realUserRoundsAfterMarker(_ history: [AgentMessage], marker: CompactMarker?, limit: Int = .max) -> Int {
        countAfterMarker(history, marker: marker, limit: limit) { message in
            message.role == .user && (AIChatViewModel.isRealUserText(message) || message.parts.contains {
                if case .imageData = $0 { return true }
                return false
            })
        }
    }

    /// One recorded assistant response approximates one request, regardless of tool count.
    /// Retries without a row and summary calls are missed; a synthetic reply can count.
    /// This is not a provider API or billing counter.
    static func estimatedModelRequestsAfterMarker(_ history: [AgentMessage], marker: CompactMarker?, limit: Int = .max) -> Int {
        countAfterMarker(history, marker: marker, limit: limit) { message in
            message.role == .assistant && !message.parts.isEmpty && !RawMessage.isLegacyBridgeRow(message)
        }
    }
}
