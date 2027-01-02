import Combine
import Foundation

extension Notification.Name {
    /// Object: the refreshed R25Region. No account or response data is attached.
    static let r28RegionRefreshed = Notification.Name("r28RegionRefreshed")
}

@MainActor
final class R28RegionRefresh: ObservableObject {
    static let shared = R28RegionRefresh()
    /// UI-only invalidation for fresh catalog metadata; never persisted.
    @Published private(set) var catalogRevision: UInt = 0

    struct Snapshot: Equatable {
        var isRefreshing = true
        var completed = 0
        var total = 0
        var failed = 0
        var failedToLoadAccounts = false
    }

    private struct Cached<Value> {
        let value: Value
        let freshUntil: TimeInterval
        init(value: Value) {
            self.value = value
            freshUntil = ProcessInfo.processInfo.systemUptime + 15 * 60
        }

        func read(freshOnly: Bool) -> Value? {
            if freshOnly && ProcessInfo.processInfo.systemUptime >= freshUntil { return nil }
            return value
        }
    }

    @Published private var snapshots: [R25Region: Snapshot] = [:]
    // Metadata only, in memory. Freshness gates reuse, not display of the last good value.
    private struct Directory {
        let models: [LLMModel]
        let userAgent: String?
        let authorizationVersion: UUID?
        let region: R25Region
    }
    private var catalogs: [String: Cached<Directory>] = [:]
    private struct Balance {
        let value: String
        let authorizationVersion: UUID?
    }
    private var balances: [String: Cached<Balance>] = [:]
    private var queue: [R25Region] = []
    private var pending: Set<R25Region> = []
    private var isDraining = false
    private var invalidated: Set<String> = []
    private let concurrencyLimit = 2

    private init() {}

    func snapshot(for region: R25Region) -> Snapshot? { snapshots[region] }

    func cachedCatalog(for account: R25Account, freshOnly: Bool = false) -> [LLMModel]? {
        guard let directory = catalogs[account.id]?.read(freshOnly: freshOnly),
              directory.authorizationVersion == account.authorizationVersion,
              directory.userAgent == R25Buddy.catalogUserAgent(for: R26Pool.instanceID(account.region)) else { return nil }
        return directory.models
    }

    func cachedBalance(for account: R25Account, freshOnly: Bool = false) -> String? {
        guard let balance = balances[account.id]?.read(freshOnly: freshOnly),
              balance.authorizationVersion == account.authorizationVersion else { return nil }
        return balance.value
    }

    // Bound both number of accounts and full model descriptors. Evicting UI
    // metadata must not revoke pool permissions or remove persisted settings.
    private func cacheCatalog(_ models: [LLMModel], for account: R25Account) {
        let ua = R25Buddy.catalogUserAgent(for: R26Pool.instanceID(account.region))
        catalogs[account.id] = Cached(value: Directory(models: models, userAgent: ua, authorizationVersion: account.authorizationVersion, region: account.region))
        catalogRevision &+= 1
        var total = catalogs.values.reduce(0) { $0 + $1.value.models.count }
        while catalogs.count > 64 || total > 4096 {
            guard let oldest = catalogs.min(by: { $0.value.freshUntil < $1.value.freshUntil }) else { break }
            total -= oldest.value.value.models.count
            catalogs.removeValue(forKey: oldest.key)
        }
    }

    func storeCatalog(_ models: [LLMModel], for account: R25Account) {
        let safe = Self.safeCatalog(models, for: account)
        guard !safe.isEmpty else { return }
        cacheCatalog(safe, for: account)
    }

    /// Fresh in-memory WorkBuddy benefits for a region/model. If account catalogs
    /// disagree, return nil rather than attributing one account's terms to another.
    func cachedBuddyBadges(modelID: String, region: R25Region) -> [R32BuddyBadge]? {
        let expectedUserAgent = R25Buddy.catalogUserAgent(for: R26Pool.instanceID(region))
        let candidates = catalogs.values.compactMap { cached -> [R32BuddyBadge]? in
            guard let directory = cached.read(freshOnly: true), directory.region == region,
                  directory.userAgent == expectedUserAgent else { return nil }
            return directory.models.first(where: { $0.id == modelID })?.workBuddyBadges ?? []
        }
        guard let first = candidates.first, candidates.dropFirst().allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    func storeBalance(_ balance: String, for account: R25Account) {
        guard Self.balanceAmount(balance, for: account) != nil else { return }
        balances[account.id] = Cached(value: Balance(value: balance, authorizationVersion: account.authorizationVersion))
    }

    func invalidate(_ accountID: String) {
        R29CreditMeter.shared.invalidate(accountID)
        catalogs[accountID] = nil
        catalogRevision &+= 1
        balances[accountID] = nil
        if isDraining { invalidated.insert(accountID) }
    }

    func start(_ region: R25Region) {
        guard pending.insert(region).inserted else { return }
        queue.append(region)
        snapshots[region] = Snapshot()
        guard !isDraining else { return }
        isDraining = true
        Task { await drain() }
    }

    private func drain() async {
        // Serialize regions so swiping both rows cannot raise the global request limit.
        while !queue.isEmpty {
            let region = queue.removeFirst()
            invalidated.removeAll()
            await refresh(region)
            snapshots[region]?.isRefreshing = false
            pending.remove(region)
            NotificationCenter.default.post(name: .r28RegionRefreshed, object: region)
        }
        invalidated.removeAll()
        isDraining = false
    }

    private func refresh(_ region: R25Region) async {
        let stored: [R25Account]
        do { stored = try await R25Vault.shared.accounts() }
        catch {
            snapshots[region]?.failedToLoadAccounts = true
            return
        }
        let localIDs = Set(stored.map { $0.id })
        catalogs = catalogs.filter { localIDs.contains($0.key) }
        balances = balances.filter { localIDs.contains($0.key) }

        let accounts = stored.filter { $0.region == region }
        snapshots[region]?.total = accounts.count + accounts.filter { !$0.isAPIKey }.count
        var remaining = accounts.makeIterator()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<concurrencyLimit {
                guard let account = remaining.next() else { break }
                group.addTask { await self.refreshAccount(account) }
            }
            while await group.next() != nil {
                if let account = remaining.next() {
                    group.addTask { await self.refreshAccount(account) }
                }
            }
        }
    }

    private func refreshAccount(_ account: R25Account) async {
        let region = account.region
        var catalogSucceeded = false
        if !invalidated.contains(account.id),
           let safe = try? await Self.loadCatalog(account),
           !safe.isEmpty, !invalidated.contains(account.id) {
            cacheCatalog(safe, for: account)
            // Confirm directory capabilities without changing pool membership or bindings.
            R26Pool.recordCatalog(Set(safe.map { $0.id }), accountID: account.id)
            catalogSucceeded = true
        }
        record(region, succeeded: catalogSucceeded)

        // API keys do not have an account balance endpoint.
        guard !account.isAPIKey else { return }
        var balanceSucceeded = false
        if !invalidated.contains(account.id),
           let balance = try? await R25Buddy.balance(account),
           !invalidated.contains(account.id), let amount = Self.balanceAmount(balance, for: account) {
            balances[account.id] = Cached(value: Balance(value: balance, authorizationVersion: account.authorizationVersion))
            R26Pool.recordBalance(amount, accountID: account.id)
            balanceSucceeded = true
        }
        record(region, succeeded: balanceSucceeded)
    }

    private func record(_ region: R25Region, succeeded: Bool) {
        guard var snapshot = snapshots[region] else { return }
        snapshot.completed += 1
        if !succeeded { snapshot.failed += 1 }
        snapshots[region] = snapshot
    }

    private nonisolated static func loadCatalog(_ account: R25Account) async throws -> [LLMModel] {
        let models = try await R25Buddy.catalog(account)
        return safeCatalog(models, for: account)
    }

    private nonisolated static func safeCatalog(_ models: [LLMModel], for account: R25Account) -> [LLMModel] {
        let credentials = [account.accessToken, account.refreshToken].compactMap { $0 }.filter { !$0.isEmpty }
        let identities = [account.uid, account.transferUIN].compactMap { $0 }
        func safeText(_ value: String) -> Bool {
            (1...256).contains(value.utf8.count)
                && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
                && !identities.contains(value)
                && !credentials.contains { value.contains($0) }
        }
        var seen: Set<String> = []
        return models.filter { model in
            safeText(model.id) && !model.id.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
                && safeText(model.displayName) && safeText(model.provider)
                && (model.reasoningEffortValues?.allSatisfy(safeText) ?? true)
                && (model.interleavedReasoningField.map(safeText) ?? true)
                && (model.voiceRole.map(safeText) ?? true)
                && seen.insert(model.id).inserted
        }
    }

    private nonisolated static func balanceAmount(_ balance: String, for account: R25Account) -> Double? {
        guard !account.isAPIKey, (1...128).contains(balance.utf8.count),
              ![account.accessToken, account.refreshToken].compactMap({ $0 }).contains(where: { !$0.isEmpty && balance.contains($0) }) else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let separators = (formatter.decimalSeparator ?? "") + (formatter.groupingSeparator ?? "")
        let allowed = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: separators))
        guard balance.unicodeScalars.allSatisfy(allowed.contains),
              let number = formatter.number(from: balance)?.doubleValue,
              number.isFinite, number >= 0 else { return nil }
        return number
    }
}
