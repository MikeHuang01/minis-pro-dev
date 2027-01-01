import Foundation

/// WorkBuddy account selection for the two new regional instances only.
/// This type never sends, retries or queues a request and never sees request bodies.
@MainActor
enum R26Pool {
    enum Policy: String, Codable, CaseIterable, Sendable {
        case roundRobin, smart, manual

        var localizedTitle: String {
            switch self {
            case .roundRobin: return R20UIStrings.text("轮询", "Round Robin")
            case .smart: return R20UIStrings.text("智能", "Smart")
            case .manual: return R20UIStrings.text("手选", "Manual")
            }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case missingSession, noMembers, noEligibleAccount, manualUnavailable
        case boundAccountRevoked, boundModelUnavailable, bindingImmutable, capacityReached

        var errorDescription: String? {
            switch self {
            case .missingSession:
                return R20UIStrings.text("无法识别当前会话，未发送请求。", "Could not identify this conversation. No request was sent.")
            case .noMembers:
                return R20UIStrings.text("请先在账号页授权此区域的账号池。", "Authorize accounts for this region in the Accounts page first.")
            case .noEligibleAccount:
                return R20UIStrings.text("此区域没有已授权且已配置该模型的账号。请检查账号和模型。", "No authorized account in this region is configured for this model. Check the accounts and models.")
            case .manualUnavailable:
                return R20UIStrings.text("请手选一个已授权且已配置该模型的账号。", "Choose an authorized account configured for this model.")
            case .boundAccountRevoked:
                return R20UIStrings.text("此会话绑定的账号已退出授权池。请手动解除绑定后重新发送。", "This conversation’s account is no longer authorized for the pool. Clear the binding before sending again.")
            case .boundModelUnavailable:
                return R20UIStrings.text("此会话绑定的账号未配置该模型。请选择该账号已配置的模型。", "The account bound to this conversation is not configured for this model. Choose one configured for that account.")
            case .bindingImmutable:
                return R20UIStrings.text("此会话已固定到授权账号，不能换号。", "This conversation is pinned to an authorized account and cannot switch accounts.")
            case .capacityReached:
                return R20UIStrings.text("当前运行期间的区域账号绑定已达上限；没有切换已有会话的账号。", "This app run has reached its regional binding limit. No existing conversation was switched.")
            }
        }
    }

    nonisolated static func instanceID(_ region: R25Region) -> String {
        switch region {
        case .cn: return "r26-workbuddy-cn"
        case .global: return "r26-workbuddy-global"
        }
    }

    nonisolated static func region(_ instanceID: String) -> R25Region? {
        switch instanceID {
        case "r26-workbuddy-cn": return .cn
        case "r26-workbuddy-global": return .global
        default: return nil
        }
    }

    private static let state = State()

    static func members(_ region: R25Region) -> Set<String> { state.settings(region).members }
    static func setMembers(_ ids: Set<String>, region: R25Region) {
        state.update(region) {
            $0.members = ids
            if let preferred = $0.preferred, !ids.contains(preferred) { $0.preferred = nil }
        }
    }
    static func policy(_ region: R25Region) -> Policy { state.settings(region).policy }
    static func setPolicy(_ value: Policy, region: R25Region) { state.update(region) { $0.policy = value } }
    static func preferred(_ region: R25Region) -> String? { state.settings(region).preferred }
    static func setPreferred(_ id: String?, region: R25Region) {
        state.update(region) { config in
            config.preferred = id.flatMap { config.members.contains($0) ? $0 : nil }
        }
    }

    /// Record only a complete, successful catalog read for this account.
    /// A failed refresh must not erase the last confirmed catalog.
    static func recordCatalog(_ ids: Set<String>, accountID: String) { state.recordCatalog(ids, accountID: accountID) }

    /// Directory or explicit local configuration; not proof of a successful call.
    static func knownModel(_ id: String, accountID: String) -> Bool {
        state.supports(id, accountID: accountID)
    }

    @discardableResult
    static func addManualModel(_ modelID: String, accountID: String) -> Bool {
        state.addManualModel(modelID, accountID: accountID)
    }

    static func invalidateAccountMetadata(_ accountID: String) { state.invalidateAccountMetadata(accountID) }

    /// A display hint only; availability/credit balance never changes routing.
    static func recordBalance(_ value: Double, accountID: String) { state.recordBalance(value, accountID: accountID) }
    static func recordBalance(_ value: Decimal, accountID: String) { state.recordBalance(value, accountID: accountID) }
    static func balance(_ accountID: String) -> Double? { state.balance(accountID) }
    static func decimalBalance(_ accountID: String) -> Decimal? { state.decimalBalance(accountID) }

    static func current(_ region: R25Region, sessionID: String) -> String? {
        state.current(region, sessionID: sessionID)
    }

    /// For an explicit user action after revocation, never a failure handler.
    @discardableResult
    static func clearRevokedBinding(_ region: R25Region, sessionID: String) -> Bool {
        state.clearRevokedBinding(region, sessionID: sessionID)
    }

    static func select(_ region: R25Region, modelID: String, sessionID: String?) async throws -> String {
        try await state.select(region, modelID: modelID, sessionID: sessionID) { try await localAccountIDs(region) }
    }

    /// Invoked only in response to explicit user choice, before a new send.
    static func bindManually(_ accountID: String, region: R25Region, modelID: String, sessionID: String) async throws {
        try await state.bindManually(accountID, region: region, modelID: modelID, sessionID: sessionID) {
            try await localAccountIDs(region)
        }
    }

    private static func localAccountIDs(_ region: R25Region) async throws -> Set<String> {
        let accounts = try await R25Vault.shared.accounts()
        let now = Date()
        return Set(accounts.lazy.filter { isLocallyUsable($0, region: region, now: now) }.map(\.id))
    }

    static func isLocallyUsable(_ account: R25Account, region: R25Region, now: Date = Date()) -> Bool {
        guard account.region == region, account.expiresAt.map({ $0 > now }) ?? true,
              R25Account.validToken(account.accessToken) else { return false }
        if account.isAPIKey { return true }
        guard R25Account.validToken(account.uid) else { return false }
        guard let domain = account.transferDomain else { return true }
        return R25Transfer.region(ofDomain: domain) == region && !domain.lowercased().contains("codebuddy.ai")
    }

    struct Settings: Codable, Equatable, Sendable {
        var members: Set<String> = []
        var policy: Policy = .roundRobin
        var preferred: String?
    }

    /// Local defaults retain pool settings and model IDs only (separately by source).
    /// Bindings, balances and scheduling history never leave memory.
    @MainActor
    final class State {
        private struct BindingKey: Hashable {
            let region: R25Region
            let sessionID: String
        }

        private let defaults: UserDefaults?
        private let bindingLimit: Int
        private var configurations: [R25Region: Settings] = [:]
        private var bindings: [BindingKey: String] = [:]
        private enum ModelSource: String {
            case catalog = "r26.workbuddy.catalog.v1"
            case manual = "r26.workbuddy.manual-models.v1"

            var bytesLimit: Int { self == .catalog ? 2 * 1024 * 1024 : 256 * 1024 }
        }
        private var loadedModelIDs: [ModelSource: [String: Set<String>]] = [:]
        private var balances: [String: Decimal] = [:]
        private var cursor: [R25Region: String] = [:]
        private var smartHistory: [R25Region: [String]] = [:]

        init(defaults: UserDefaults? = .standard, bindingLimit: Int = 8192) {
            self.defaults = defaults
            self.bindingLimit = bindingLimit
        }

        private func defaultsKey(_ region: R25Region) -> String { "r26.workbuddy.pool." + region.rawValue + ".v1" }

        func settings(_ region: R25Region) -> Settings {
            if let config = configurations[region] { return config }
            let loaded: Settings
            if let data = defaults?.data(forKey: defaultsKey(region)), data.count <= 80 * 1024,
               let decoded = try? JSONDecoder().decode(Settings.self, from: data), Self.validSettings(decoded) {
                loaded = decoded
            } else {
                loaded = Settings()
            }
            configurations[region] = loaded
            return loaded
        }

        func update(_ region: R25Region, _ change: (inout Settings) -> Void) {
            let old = settings(region)
            var next = old
            change(&next)
            guard Self.validSettings(next), next != old else { return }
            configurations[region] = next
            if let defaults, let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: defaultsKey(region)) }
            if next.members != old.members {
                smartHistory[region]?.removeAll { !next.members.contains($0) }
            }
        }

        private nonisolated static func validSettings(_ settings: Settings) -> Bool {
            settings.members.count <= 1_000 && settings.members.allSatisfy(isAccountID) &&
                (settings.preferred.map { settings.members.contains($0) } ?? true)
        }

        private nonisolated static func isAccountID(_ id: String) -> Bool {
            id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        private nonisolated static func validCatalog(_ ids: Set<String>) -> Bool {
            ids.count <= 2_048 && ids.allSatisfy { id in
                !id.isEmpty && id.utf8.count <= 256 &&
                    !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            }
        }

        private nonisolated static func validManualID(_ id: String) -> Bool {
            !id.contains("://") && !id.isEmpty && id.utf8.count <= 256 &&
                !id.unicodeScalars.contains {
                    CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) ||
                        $0.properties.generalCategory == .format
                }
        }

        private func modelIDs(_ source: ModelSource) -> [String: Set<String>] {
            if let loaded = loadedModelIDs[source] { return loaded }
            let result: [String: Set<String>]
            if let data = defaults?.data(forKey: source.rawValue), data.count <= source.bytesLimit,
               let decoded = try? JSONDecoder().decode([String: Set<String>].self, from: data),
               decoded.count <= 1_000, decoded.allSatisfy({ entry in
                   Self.isAccountID(entry.key) && (source == .catalog ? Self.validCatalog(entry.value) :
                       entry.value.count <= 128 && entry.value.allSatisfy(Self.validManualID))
               }) {
                result = decoded
            } else {
                result = [:]
            }
            loadedModelIDs[source] = result
            return result
        }

        func recordCatalog(_ ids: Set<String>, accountID: String) {
            guard Self.isAccountID(accountID), Self.validCatalog(ids) else { return }
            var next = modelIDs(.catalog)
            guard next[accountID, default: []] != ids else { return }
            // If a larger replacement cannot be cached, do not retain stale claims for this account.
            next[accountID] = ids.isEmpty ? nil : ids
            if !persistModelIDs(next, source: .catalog) {
                next.removeValue(forKey: accountID)
                _ = persistModelIDs(next, source: .catalog)
            }
        }

        func addManualModel(_ modelID: String, accountID: String) -> Bool {
            guard Self.isAccountID(accountID), Self.validManualID(modelID) else { return false }
            var next = modelIDs(.manual)
            if next[accountID]?.contains(modelID) == true { return true }
            guard (next[accountID]?.count ?? 0) < 128 else { return false }
            next[accountID, default: []].insert(modelID)
            return persistModelIDs(next, source: .manual)
        }

        private func persistModelIDs(_ next: [String: Set<String>], source: ModelSource) -> Bool {
            guard next.count <= 1_000, let data = try? JSONEncoder().encode(next),
                  data.count <= source.bytesLimit else { return false }
            loadedModelIDs[source] = next
            if next.isEmpty { defaults?.removeObject(forKey: source.rawValue) }
            else { defaults?.set(data, forKey: source.rawValue) }
            return true
        }

        func invalidateAccountMetadata(_ accountID: String) {
            recordCatalog([], accountID: accountID)
            var manual = modelIDs(.manual)
            if manual.removeValue(forKey: accountID) != nil { _ = persistModelIDs(manual, source: .manual) }
            balances.removeValue(forKey: accountID)
        }

        func supports(_ modelID: String, accountID: String) -> Bool {
            modelIDs(.catalog)[accountID]?.contains(modelID) == true || modelIDs(.manual)[accountID]?.contains(modelID) == true
        }

        func recordBalance(_ value: Double, accountID: String) {
            guard value.isFinite, let decimal = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) else { return }
            recordBalance(decimal, accountID: accountID)
        }

        func recordBalance(_ value: Decimal, accountID: String) {
            guard Self.isAccountID(accountID), !value.isNaN,
                  balances[accountID] != nil || balances.count < 1_000 else { return }
            balances[accountID] = value
        }

        func balance(_ accountID: String) -> Double? { balances[accountID].map { NSDecimalNumber(decimal: $0).doubleValue } }
        func decimalBalance(_ accountID: String) -> Decimal? { balances[accountID] }

        func current(_ region: R25Region, sessionID: String) -> String? {
            bindings[BindingKey(region: region, sessionID: sessionID)]
        }

        func clearRevokedBinding(_ region: R25Region, sessionID: String) -> Bool {
            let key = BindingKey(region: region, sessionID: sessionID)
            guard let id = bindings[key], !settings(region).members.contains(id) else { return false }
            bindings.removeValue(forKey: key)
            return true
        }

        private func validatedBinding(_ key: BindingKey, modelID: String) throws -> String? {
            guard let id = bindings[key] else { return nil }
            guard settings(key.region).members.contains(id) else { throw Failure.boundAccountRevoked }
            guard supports(modelID, accountID: id) else { throw Failure.boundModelUnavailable }
            return id
        }

        private func bindingKey(_ region: R25Region, sessionID: String?) throws -> BindingKey {
            guard let sessionID, sessionID.utf8.count <= 256,
                  !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.missingSession }
            try Task.checkCancellation()
            return BindingKey(region: region, sessionID: sessionID)
        }

        private func checkManualBinding(_ key: BindingKey, accountID: String, modelID: String) throws -> Bool {
            let config = settings(key.region)
            if let id = bindings[key], config.members.contains(id) {
                guard id == accountID else { throw Failure.bindingImmutable }
                guard supports(modelID, accountID: id) else { throw Failure.boundModelUnavailable }
                return true
            }
            guard bindings[key] != nil || bindings.count < bindingLimit else { throw Failure.capacityReached }
            guard config.members.contains(accountID), supports(modelID, accountID: accountID) else {
                throw Failure.manualUnavailable
            }
            return false
        }

        func bindManually(_ accountID: String, region: R25Region, modelID: String, sessionID: String,
                          localAccountIDs: @MainActor () async throws -> Set<String>) async throws {
            let key = try bindingKey(region, sessionID: sessionID)
            if try checkManualBinding(key, accountID: accountID, modelID: modelID) { return }
            let localIDs = try await localAccountIDs()
            try Task.checkCancellation()
            if try checkManualBinding(key, accountID: accountID, modelID: modelID) { return }
            guard localIDs.contains(accountID) else { throw Failure.manualUnavailable }
            bindings[key] = accountID
        }

        func select(_ region: R25Region, modelID: String, sessionID: String?,
                    localAccountIDs: @MainActor () async throws -> Set<String>) async throws -> String {
            let key = try bindingKey(region, sessionID: sessionID)
            if let bound = try validatedBinding(key, modelID: modelID) { return bound }
            guard bindings.count < bindingLimit else { throw Failure.capacityReached }
            guard !settings(region).members.isEmpty else { throw Failure.noMembers }

            let localIDs = try await localAccountIDs()
            try Task.checkCancellation()
            // Pool settings or another send may have changed during the local Vault read.
            if let bound = try validatedBinding(key, modelID: modelID) { return bound }
            guard bindings.count < bindingLimit else { throw Failure.capacityReached }
            let config = settings(region)
            guard !config.members.isEmpty else { throw Failure.noMembers }
            let confirmed = modelIDs(.catalog)
            let manual = modelIDs(.manual)
            let eligible = config.members.intersection(localIDs).filter {
                confirmed[$0]?.contains(modelID) == true || manual[$0]?.contains(modelID) == true
            }
            let selected: String
            switch config.policy {
            case .manual:
                guard let id = config.preferred, eligible.contains(id) else { throw Failure.manualUnavailable }
                selected = id
            case .roundRobin:
                guard let first = eligible.min() else { throw Failure.noEligibleAccount }
                selected = cursor[region].flatMap { last in eligible.lazy.filter { $0 > last }.min() } ?? first
                cursor[region] = selected
            case .smart:
                guard !eligible.isEmpty else { throw Failure.noEligibleAccount }
                var history = smartHistory[region] ?? []
                let unassigned = eligible.subtracting(history)
                guard let id = config.preferred.flatMap({ eligible.contains($0) ? $0 : nil })
                    ?? unassigned.min() ?? history.first(where: { eligible.contains($0) }) else { throw Failure.noEligibleAccount }
                // User preference, then least recently assigned to a *new conversation*.
                // No usage, credit, request failure, or rate-limit data enter this choice.
                selected = id
                history.removeAll { $0 == id }
                history.append(id)
                smartHistory[region] = history
            }
            bindings[key] = selected
            return selected
        }
    }
}
