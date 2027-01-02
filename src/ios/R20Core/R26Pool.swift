import Foundation

/// Only the ordinary pre-stream dispatch may authorize a replacement. Never carries credentials.
enum R33PoolDispatch {
    @TaskLocal static var replacement: Replacement?
    struct Replacement: Sendable {
        let region: R25Region
        let session: String
        let model: String
        let prior: String
        let target: String
        let revision: UUID
        let settings: R26Pool.Settings
        let valid: @MainActor @Sendable () -> Bool
    }
    enum Decision { case unchanged, replace(Replacement), exhausted }
}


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
        case boundAccountRevoked, boundModelUnavailable, bindingImmutable, capacityReached, reservationExpired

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
            case .reservationExpired:
                return R20UIStrings.text("发送前账号状态已改变，未发送请求。请重新发送。", "The account selection changed before sending. No request was sent. Please try again.")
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
    static func recoveryEnabled(_ region: R25Region) -> Bool { state.settings(region).canRecover }
    static func setRecovery(_ enabled: Bool, region: R25Region) {
        state.update(region) { $0.recoverAuthorization = enabled && $0.policy != .manual }
    }

    static func recovery(_ region: R25Region, model: String, session: String,
                         failed: Set<String>, ticket: R25Vault.SendTicket?,
                         valid: @escaping @MainActor @Sendable () -> Bool) async throws -> R33PoolDispatch.Decision {
        let settings = state.settings(region)
        guard settings.canRecover, let prior = current(region, sessionID: session) else {
            if ticket != nil { throw CancellationError() }
            return .unchanged
        }
        let (accounts, revision) = try await R25Vault.shared.routingSnapshot()
        try Task.checkCancellation()
        guard valid(), settings == state.settings(region), current(region, sessionID: session) == prior,
              ticket.map({ $0.id == prior && $0.revision == revision }) ?? true else { throw CancellationError() }
        guard let bound = accounts.first(where: { $0.region == region && $0.id == prior }),
              settings.members.contains(prior), state.supports(model, accountID: prior) else {
            if ticket != nil { throw CancellationError() }
            return .unchanged
        }
        let health = R32AccountHealth.shared
        guard failed.contains(prior) || health.incident(for: bound) != nil ||
              bound.expiresAt.map({ $0 <= Date() }) == true else { return .unchanged }
        let usable = Set(accounts.filter { isLocallyUsable($0, region: region) && health.incident(for: $0) == nil }.map(\.id))
        return try state.replacement(region, model: model, session: session, prior: prior,
                                     candidates: usable.subtracting(failed), revision: revision, valid: valid)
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

    struct Reservation: Sendable {
        let accountID: String
        fileprivate let token: UUID
    }

    /// `persist` is an opt-in for a verified ordinary stored conversation only.
    static func reserve(_ region: R25Region, modelID: String, sessionID: String?,
                        persist: Bool = false) async throws -> Reservation {
        try await state.reserve(region, modelID: modelID, sessionID: sessionID, persist: persist) {
            if persist, recoveryEnabled(region), let sessionID, current(region, sessionID: sessionID) == nil {
                let rows = try await R25Vault.shared.accounts()
                return Set(rows.filter { isLocallyUsable($0, region: region) && R32AccountHealth.shared.incident(for: $0) == nil }.map(\.id))
            }
            return try await localAccountIDs(region)
        }
    }

    /// Call immediately before handing the request to transport. Never retry here.
    static func commitSend(_ reservation: Reservation) throws { try state.commitSend(reservation) }
    static func cancel(_ reservation: Reservation) { state.cancel(reservation) }

    /// Permanently deleted conversations only. Revocation intentionally keeps a binding tombstone.
    static func removeSessionBindings(sessionID: String) { state.removeSessionBindings(sessionID: sessionID) }

    /// Read-only preflight. Supply local IDs at send time to include Vault availability.
    static func eligibilityFailure(_ region: R25Region, modelID: String, sessionID: String?,
                                   localIDs: Set<String>? = nil) -> Failure? {
        state.eligibilityFailure(region, modelID: modelID, sessionID: sessionID, localIDs: localIDs)
    }

    /// Read a single local snapshot; never probes providers and returns no credential material.
    static func availableInventory(forRecovery session: String? = nil) async throws -> [R25Region: Set<String>] {
        let accounts = try await R25Vault.shared.accounts()
        try Task.checkCancellation()
        let now = Date()
        return Dictionary(uniqueKeysWithValues: R25Region.allCases.map { region in
            let recover = session != nil && recoveryEnabled(region)
            var ids = Set(accounts.filter { isLocallyUsable($0, region: region, now: now) &&
                (!recover || R32AccountHealth.shared.incident(for: $0) == nil) }.map(\.id))
            // A still-enrolled expired binding belongs to the inner recovery planner.
            if recover, let session, let bound = current(region, sessionID: session), members(region).contains(bound),
               accounts.contains(where: { $0.id == bound && $0.region == region }) { ids.insert(bound) }
            return (region, ids)
        })
    }

    /// Invoked only in response to explicit user choice, before a new send.
    static func bindManually(_ accountID: String, region: R25Region, modelID: String, sessionID: String) async throws {
        try await state.bindManually(accountID, region: region, modelID: modelID, sessionID: sessionID) {
            try await localAccountIDs(region)
        }
    }

    /// Explicitly replace a failed pooled account after the user confirms. This
    /// changes only the durable session binding; it never creates or sends a request.
    static func rebindAfterAuthorizationFailure(_ accountID: String, expectedBoundAccountID: String,
                                                region: R25Region, modelID: String, sessionID: String,
                                                expectedAuthorization: R25Account,
                                                stillCurrent: @MainActor () -> Bool) async throws {
        try await state.rebindAfterAuthorizationFailure(
            accountID, expectedBoundAccountID: expectedBoundAccountID, region: region,
            modelID: modelID, sessionID: sessionID, expectedAuthorization: expectedAuthorization,
            stillCurrent: stillCurrent
        ) { try await R25Vault.shared.accounts() }
    }

    /// Read-only UI guard; pending reservations are never exposed or persisted.
    static func hasPendingReservation(region: R25Region, sessionID: String) -> Bool {
        state.hasPendingReservation(region: region, sessionID: sessionID)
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
        var policy: Policy = .smart
        var preferred: String?
        var recoverAuthorization: Bool?
        var canRecover: Bool { recoverAuthorization == true && policy != .manual }
    }

    /// Local defaults retain settings, model IDs and explicitly opted-in ordinary bindings.
    /// Reservations, private/temporary bindings, balances and scheduling state stay in memory.
    @MainActor
    final class State {
        private struct BindingKey: Hashable {
            let region: R25Region
            let sessionID: String
        }

        private let defaults: UserDefaults?
        private let bindingLimit: Int
        private var configurations: [R25Region: Settings] = [:]
        private struct Pending {
            let key: BindingKey
            let accountID: String
            let modelID: String
            let policy: Policy?
            let persist: Bool
            let replacement: R33PoolDispatch.Replacement?
        }

        private var bindings: [BindingKey: String] = [:]
        private var pending: [UUID: Pending] = [:]
        private var pendingKeys: [BindingKey: Set<UUID>] = [:]
        private var storedBindings: [R25Region: [String: String]] = [:]
        private var removalGeneration: UInt64 = 0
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
        private func bindingDefaultsKey(_ region: R25Region) -> String { "r29.workbuddy.bindings." + region.rawValue + ".v1" }

        private func durableBindings(_ region: R25Region) -> [String: String] {
            if let loaded = storedBindings[region] { return loaded }
            var loaded: [String: String] = [:]
            if let data = defaults?.data(forKey: bindingDefaultsKey(region)), data.count <= 4 * 1024 * 1024,
               let decoded = try? JSONDecoder().decode([String: String].self, from: data),
               decoded.count <= 8_192,
               decoded.allSatisfy({ Self.isStorableSessionID($0.key) && Self.isAccountID($0.value) }) {
                loaded = decoded
            }
            storedBindings[region] = loaded
            return loaded
        }

        private func storeBinding(_ accountID: String?, for key: BindingKey) throws {
            var value = durableBindings(key.region)
            guard value[key.sessionID] != accountID else { return }
            guard accountID == nil || value[key.sessionID] != nil || value.count < min(bindingLimit, 8_192) else {
                throw Failure.capacityReached
            }
            value[key.sessionID] = accountID
            if !value.isEmpty {
                let data = try JSONEncoder().encode(value)
                guard data.count <= 4 * 1024 * 1024 else { throw Failure.capacityReached }
                defaults?.set(data, forKey: bindingDefaultsKey(key.region))
            } else {
                defaults?.removeObject(forKey: bindingDefaultsKey(key.region))
            }
            storedBindings[key.region] = value
        }

        private nonisolated static func isStorableSessionID(_ id: String) -> Bool {
            !id.isEmpty && id.utf8.count <= 256 &&
                !id.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }

        private func boundAccount(_ key: BindingKey, includeStored: Bool = true) -> String? {
            (includeStored ? durableBindings(key.region)[key.sessionID] : nil) ?? bindings[key]
        }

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
            if next.policy == .manual || next.members.isEmpty { next.recoverAuthorization = nil }
            guard Self.validSettings(next), next != old else { return }
            configurations[region] = next
            if let defaults, let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: defaultsKey(region)) }
            if next.members != old.members {
                smartHistory[region]?.removeAll { !next.members.contains($0) }
            }
            if next.policy != old.policy || next.preferred != old.preferred || next.canRecover != old.canRecover {
                let keys = Set(pending.values.lazy.filter { $0.key.region == region && $0.policy != nil }.map(\.key))
                for key in keys { discardPending(for: key) }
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
            boundAccount(BindingKey(region: region, sessionID: sessionID))
        }

        func clearRevokedBinding(_ region: R25Region, sessionID: String) -> Bool {
            let key = BindingKey(region: region, sessionID: sessionID)
            guard let id = boundAccount(key), !settings(region).members.contains(id) else { return false }
            do { try storeBinding(nil, for: key) } catch { return false }
            discardPending(for: key)
            bindings.removeValue(forKey: key)
            return true
        }

        func removeSessionBindings(sessionID: String) {
            removalGeneration &+= 1
            for region in R25Region.allCases {
                let key = BindingKey(region: region, sessionID: sessionID)
                discardPending(for: key)
                bindings.removeValue(forKey: key)
                try? storeBinding(nil, for: key)
            }
        }

        private func validate(_ id: String, region: R25Region, modelID: String, localIDs: Set<String>? = nil) throws {
            guard settings(region).members.contains(id), localIDs?.contains(id) != false else {
                throw Failure.boundAccountRevoked
            }
            guard supports(modelID, accountID: id) else { throw Failure.boundModelUnavailable }
        }

        private func validatedBinding(_ key: BindingKey, modelID: String) throws -> String? {
            guard let id = boundAccount(key) else { return nil }
            try validate(id, region: key.region, modelID: modelID)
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
            if let id = boundAccount(key), config.members.contains(id) {
                guard id == accountID else { throw Failure.bindingImmutable }
                guard supports(modelID, accountID: id) else { throw Failure.boundModelUnavailable }
                return true
            }
            guard boundAccount(key) != nil || bindings.count < bindingLimit else { throw Failure.capacityReached }
            guard config.members.contains(accountID), supports(modelID, accountID: accountID) else {
                throw Failure.manualUnavailable
            }
            return false
        }

        func bindManually(_ accountID: String, region: R25Region, modelID: String, sessionID: String,
                          localAccountIDs: @MainActor () async throws -> Set<String>) async throws {
            let key = try bindingKey(region, sessionID: sessionID)
            if try checkManualBinding(key, accountID: accountID, modelID: modelID) { return }
            let generation = removalGeneration
            let localIDs = try await localAccountIDs()
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw Failure.reservationExpired }
            if try checkManualBinding(key, accountID: accountID, modelID: modelID) { return }
            guard localIDs.contains(accountID) else { throw Failure.manualUnavailable }
            try storeBinding(nil, for: key)
            discardPending(for: key)
            bindings[key] = accountID
        }

        func hasPendingReservation(region: R25Region, sessionID: String) -> Bool {
            let key = BindingKey(region: region, sessionID: sessionID)
            return !(pendingKeys[key]?.isEmpty ?? true)
        }

        func rebindAfterAuthorizationFailure(_ accountID: String, expectedBoundAccountID: String,
                                             region: R25Region, modelID: String, sessionID: String,
                                             expectedAuthorization: R25Account,
                                             stillCurrent: @MainActor () -> Bool,
                                             accounts: @MainActor () async throws -> [R25Account]) async throws {
            let key = try bindingKey(region, sessionID: sessionID)
            guard !expectedBoundAccountID.isEmpty,
                  durableBindings(region)[sessionID] == expectedBoundAccountID,
                  boundAccount(key) == expectedBoundAccountID else {
                throw Failure.reservationExpired
            }
            guard !hasPendingReservation(region: region, sessionID: sessionID) else {
                throw Failure.reservationExpired
            }
            let generation = removalGeneration
            let config = settings(region)
            guard config.policy != .manual || config.preferred == accountID else {
                throw Failure.manualUnavailable
            }
            let inventory = try await accounts()
            try Task.checkCancellation()
            guard stillCurrent(), generation == removalGeneration,
                  durableBindings(region)[sessionID] == expectedBoundAccountID,
                  boundAccount(key) == expectedBoundAccountID,
                  !hasPendingReservation(region: region, sessionID: sessionID), settings(region) == config else {
                throw Failure.reservationExpired
            }
            guard let account = inventory.first(where: { $0.id == accountID }),
                  account.matchesAuthorization(of: expectedAuthorization),
                  R26Pool.isLocallyUsable(account, region: region), config.members.contains(accountID),
                  supports(modelID, accountID: accountID) else { throw Failure.manualUnavailable }
            try storeBinding(accountID, for: key)
            bindings.removeValue(forKey: key)
        }

        func eligibilityFailure(_ region: R25Region, modelID: String, sessionID: String?,
                                localIDs: Set<String>? = nil) -> Failure? {
            do {
                if let sessionID {
                    let key = BindingKey(region: region, sessionID: sessionID)
                    if let id = boundAccount(key) ?? pendingAccount(key)?.accountID {
                        try validate(id, region: region, modelID: modelID, localIDs: localIDs)
                        return nil
                    }
                }
                _ = try choose(region, modelID: modelID, localIDs: localIDs)
                return nil
            } catch {
                return (error as? Failure) ?? .noEligibleAccount
            }
        }

        private func pendingAccount(_ key: BindingKey) -> Pending? {
            pendingKeys[key]?.first.flatMap { pending[$0] }
        }

        private func discardPending(for key: BindingKey) {
            for token in pendingKeys.removeValue(forKey: key) ?? [] { pending.removeValue(forKey: token) }
        }

        func cancel(_ reservation: Reservation) {
            guard let item = pending.removeValue(forKey: reservation.token) else { return }
            pendingKeys[item.key]?.remove(reservation.token)
            if pendingKeys[item.key]?.isEmpty == true { pendingKeys.removeValue(forKey: item.key) }
        }

        func replacement(_ region: R25Region, model: String, session: String, prior: String,
                         candidates: Set<String>, revision: UUID,
                         valid: @escaping @MainActor @Sendable () -> Bool) throws -> R33PoolDispatch.Decision {
            let config = settings(region)
            guard config.canRecover, config.members.contains(prior), supports(model, accountID: prior),
                  durableBindings(region)[session] == prior, !hasPendingReservation(region: region, sessionID: session),
                  valid() else { throw Failure.reservationExpired }
            do {
                let target = try choose(region, modelID: model, localIDs: candidates.subtracting([prior]))
                return .replace(.init(region: region, session: session, model: model, prior: prior, target: target,
                                      revision: revision, settings: config, valid: valid))
            } catch Failure.noEligibleAccount { return .exhausted }
        }

        func reserve(_ region: R25Region, modelID: String, sessionID: String?, persist: Bool = false,
                     localAccountIDs: @MainActor () async throws -> Set<String>) async throws -> Reservation {
            let key = try bindingKey(region, sessionID: sessionID)
            guard !persist || Self.isStorableSessionID(key.sessionID) else { throw Failure.missingSession }
            guard !settings(region).members.isEmpty || boundAccount(key, includeStored: persist) != nil else {
                throw Failure.noMembers
            }
            let generation = removalGeneration
            let localIDs = try await localAccountIDs()
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw Failure.reservationExpired }
            guard pending.count < bindingLimit else { throw Failure.capacityReached }
            let id: String
            let policy: Policy?
            let replacement = R33PoolDispatch.replacement
            if let change = replacement {
                guard persist, change.region == region, change.model == modelID, change.session == key.sessionID,
                      change.valid(), settings(region) == change.settings, change.settings.canRecover,
                      durableBindings(region)[key.sessionID] == change.prior, pendingAccount(key) == nil else { throw CancellationError() }
                id = change.target
                try validate(id, region: region, modelID: modelID, localIDs: localIDs)
                policy = change.settings.policy
            } else if let bound = boundAccount(key, includeStored: persist) {
                guard pendingAccount(key)?.replacement == nil else { throw Failure.reservationExpired }
                try validate(bound, region: region, modelID: modelID, localIDs: localIDs)
                id = bound
                policy = nil
            } else if let existing = pendingAccount(key) {
                guard existing.persist == persist else { throw Failure.reservationExpired }
                try validate(existing.accountID, region: region, modelID: modelID, localIDs: localIDs)
                id = existing.accountID
                policy = existing.policy
            } else {
                guard persist || bindings.count < bindingLimit else { throw Failure.capacityReached }
                let reserved = Set(pending.values.lazy.filter { $0.key.region == region && $0.policy != nil }.map(\.accountID))
                id = try choose(region, modelID: modelID, localIDs: localIDs, avoiding: reserved)
                policy = settings(region).policy
            }
            let token = UUID()
            pending[token] = Pending(key: key, accountID: id, modelID: modelID, policy: policy, persist: persist, replacement: replacement)
            pendingKeys[key, default: []].insert(token)
            return Reservation(accountID: id, token: token)
        }

        func commitSend(_ reservation: Reservation) throws {
            guard let item = pending[reservation.token] else { throw Failure.reservationExpired }
            defer { cancel(reservation) }
            try Task.checkCancellation()
            let key = item.key
            let config = settings(key.region)
            try validate(item.accountID, region: key.region, modelID: item.modelID)
            let bound = boundAccount(key, includeStored: item.persist)
            if let change = item.replacement {
                guard change.valid(), change.settings == config, config.canRecover, bound == change.prior,
                      item.accountID == change.target, pendingKeys[key]?.count == 1,
                      supports(item.modelID, accountID: change.prior) else { throw CancellationError() }
            } else if let bound {
                guard bound == item.accountID else { throw Failure.bindingImmutable }
            } else {
                guard let policy = item.policy, config.policy == policy,
                      policy != .manual || config.preferred == item.accountID else { throw Failure.reservationExpired }
                guard item.persist || bindings.count < bindingLimit else { throw Failure.capacityReached }
            }
            if item.persist {
                try storeBinding(item.accountID, for: key)
                bindings.removeValue(forKey: key)
            } else { bindings[key] = item.accountID }
            if bound == nil || item.replacement != nil, let policy = item.policy {
                noteAssignment(item.accountID, region: key.region, policy: policy)
            }
        }

        private func choose(_ region: R25Region, modelID: String, localIDs: Set<String>?,
                            avoiding reserved: Set<String> = []) throws -> String {
            let config = settings(region)
            guard !config.members.isEmpty else { throw Failure.noMembers }
            let eligible = config.members.filter { localIDs?.contains($0) != false && supports(modelID, accountID: $0) }
            switch config.policy {
            case .manual:
                guard let id = config.preferred, eligible.contains(id) else { throw Failure.manualUnavailable }
                return id
            case .roundRobin:
                let unreserved = eligible.subtracting(reserved)
                let options = unreserved.isEmpty ? eligible : unreserved
                guard let first = options.min() else { throw Failure.noEligibleAccount }
                return cursor[region].flatMap { last in options.lazy.filter { $0 > last }.min() } ?? first
            case .smart:
                let unreserved = eligible.subtracting(reserved)
                let options = unreserved.isEmpty ? eligible : unreserved
                let history = smartHistory[region] ?? []
                guard let id = options.subtracting(history).min() ?? history.first(where: { options.contains($0) }) else {
                    throw Failure.noEligibleAccount
                }
                return id
            }
        }

        private func noteAssignment(_ id: String, region: R25Region, policy: Policy) {
            switch policy {
            case .manual: break
            case .roundRobin: cursor[region] = id
            case .smart:
                smartHistory[region, default: []].removeAll { $0 == id }
                smartHistory[region, default: []].append(id)
            }
        }

        func select(_ region: R25Region, modelID: String, sessionID: String?,
                    localAccountIDs: @MainActor () async throws -> Set<String>) async throws -> String {
            let key = try bindingKey(region, sessionID: sessionID)
            if let bound = try validatedBinding(key, modelID: modelID) { return bound }
            guard bindings.count < bindingLimit else { throw Failure.capacityReached }
            guard !settings(region).members.isEmpty else { throw Failure.noMembers }

            let generation = removalGeneration
            let localIDs = try await localAccountIDs()
            try Task.checkCancellation()
            guard generation == removalGeneration else { throw Failure.reservationExpired }
            // Pool settings or another send may have changed during the local Vault read.
            if let bound = try validatedBinding(key, modelID: modelID) { return bound }
            guard bindings.count < bindingLimit else { throw Failure.capacityReached }
            let selected = try choose(region, modelID: modelID, localIDs: localIDs)
            noteAssignment(selected, region: region, policy: settings(region).policy)
            bindings[key] = selected
            return selected
        }
    }
}
