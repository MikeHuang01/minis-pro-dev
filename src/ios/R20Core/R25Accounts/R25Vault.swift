import Foundation
import Security

/// A single local Keychain item holds a versioned snapshot. Batch edits either replace
/// the whole item or leave the previous item intact. A failed read never implies absence.
actor R25Vault {
    static let shared = R25Vault(storage: R25KeychainVaultStorage())
    private static let maximumSnapshotBytes = 4 * 1024 * 1024
    private static let maximumAccounts = 1_000

    enum Failure: LocalizedError, Equatable {
        case keychain(OSStatus), damagedSnapshot, invalidAccount, snapshotTooLarge

        var errorDescription: String? {
            switch self {
            case .keychain(errSecInteractionNotAllowed): return String(localized: "Unlock this device and try again.")
            case .keychain: return String(localized: "The local Keychain is unavailable. Try again later.")
            case .damagedSnapshot: return String(localized: "The local account store could not be read. No accounts were changed.")
            case .invalidAccount: return String(localized: "The account has invalid credential or identity fields.")
            case .snapshotTooLarge: return String(localized: "The local account store exceeds its size limit.")
            }
        }
    }

    private struct Snapshot: Codable {
        let version: Int
        let accounts: [R25Account]
    }

    // A request may wait for a network lease after being signed. Never retain a
    // second token in its ticket or assume a still-valid account just from its ID.
    struct SendTicket: Sendable {
        let revision: UUID
        let id: String
        let authorization: UUID?
        let started = Date()
        fileprivate let expiresAt: Date?
    }
    private var revision = UUID()

    func routingSnapshot() throws -> ([R25Account], UUID) { (try accounts(), revision) }

    func accountForSend(_ id: String) throws -> (R25Account, SendTicket) {
        guard let account = try accounts().first(where: { $0.id == id }) else { throw R25Buddy.Failure.missing }
        return (account, SendTicket(revision: revision, id: id, authorization: account.authorizationVersion,
                                    expiresAt: account.expiresAt))
    }

    func validateSend(_ ticket: SendTicket, now: Date = Date()) throws {
        try Task.checkCancellation()
        if let expiry = ticket.expiresAt, expiry <= now { throw R25Buddy.Failure.expired }
        if R33PoolDispatch.replacement != nil, ticket.revision != revision { throw CancellationError() }
        guard ticket.revision != revision else { return }
        // Legacy rows have no generation. Any intervening write makes them uncertain.
        guard let version = ticket.authorization,
              try accounts().contains(where: { $0.id == ticket.id && $0.authorizationVersion == version })
        else { throw CancellationError() }
    }

    private let storage: any R25VaultStorage

    init(storage: any R25VaultStorage) { self.storage = storage }

    func accounts() throws -> [R25Account] {
        guard let bytes = try storage.read() else { return [] }
        guard bytes.count <= Self.maximumSnapshotBytes,
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: bytes),
              snapshot.version == 1, snapshot.accounts.count <= Self.maximumAccounts,
              snapshot.accounts.allSatisfy(Self.isValid),
              Set(snapshot.accounts.map { $0.id }).count == snapshot.accounts.count else {
            throw Failure.damagedSnapshot
        }
        return snapshot.accounts
    }

    /// Atomically upsert selected accounts. An empty batch does not clear the vault.
    func save(_ accounts: [R25Account]) throws {
        _ = try merge(accounts, replaceExisting: true)
    }

    /// A confirmed import cannot blindly overwrite accounts added after its preview appeared.
    func insertNew(_ accounts: [R25Account]) throws -> Int {
        try merge(accounts, replaceExisting: false)
    }

    private func merge(_ batch: [R25Account], replaceExisting: Bool) throws -> Int {
        guard !batch.isEmpty else { return 0 }
        guard batch.count <= Self.maximumAccounts else { throw Failure.snapshotTooLarge }
        guard batch.allSatisfy(Self.isValid) else { throw Failure.invalidAccount }
        var merged = try accounts()
        let priorCount = merged.count
        var positions = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.id, $0.offset) })
        for var account in batch {
            account.authorizationVersion = UUID()
            if let index = positions[account.id] {
                if replaceExisting { merged[index] = account }
            } else {
                positions[account.id] = merged.count
                merged.append(account)
            }
        }
        let inserted = merged.count - priorCount
        if replaceExisting || inserted > 0 { try write(merged) }
        return inserted
    }

    /// Read/modify the latest snapshot so editing an alias cannot roll back a new token.
    func rename(id: String, label: String) throws {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var current = try accounts()
        guard let index = current.firstIndex(where: { $0.id == id }),
              name.unicodeScalars.count <= 64,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              ![current[index].accessToken, current[index].refreshToken].compactMap({ $0 }).contains(where: { name.contains($0) })
        else { throw Failure.invalidAccount }
        current[index].label = name
        try write(current)
    }

    /// Explicit reauthorization only. Never resurrect a row deleted during preview.
    func replaceExisting(_ account: R25Account) throws {
        var current = try accounts()
        guard let index = current.firstIndex(where: { $0.id == account.id }),
              current[index].isAPIKey == account.isAPIKey,
              current[index].region == account.region else { throw Failure.invalidAccount }
        var replacement = account
        replacement.authorizationVersion = UUID()
        replacement.label = current[index].label
        current[index] = replacement
        try write(current)
        R26GatewayGrants.revoke(account.id)
    }

    func remove(id: String) throws {
        var current = try accounts()
        guard let index = current.firstIndex(where: { $0.id == id }) else { return }
        current.remove(at: index)
        try write(current)
        R26GatewayGrants.revoke(id)
    }

    private func write(_ accounts: [R25Account]) throws {
        guard accounts.count <= Self.maximumAccounts else { throw Failure.snapshotTooLarge }
        guard let data = try? JSONEncoder().encode(Snapshot(version: 1, accounts: accounts)) else { throw Failure.invalidAccount }
        guard data.count <= Self.maximumSnapshotBytes else { throw Failure.snapshotTooLarge }
        // No delete-then-add, stale in-memory cache, or fallback to plaintext storage.
        try storage.write(data)
        revision = UUID()
    }

    private static func isValid(_ account: R25Account) -> Bool {
        guard account.id == R25Account.identifier(region: account.region, uid: account.uid),
              account.uid == R25Account.normalizedUID(account.uid), R25Account.validUID(account.uid),
              account.label.utf8.count <= 512, R25Account.validToken(account.accessToken),
              account.refreshToken.map(R25Account.validToken) ?? true,
              account.expiresAt?.timeIntervalSince1970.isFinite ?? true,
              account.transferRefreshExpiresAt?.timeIntervalSince1970.isFinite ?? true,
              account.transferUIN.map(R25Account.validUID) ?? true else { return false }
        if account.isAPIKey {
            return account.refreshToken == nil && account.transferDomain == nil &&
                account.transferUIN == nil && account.transferRefreshExpiresAt == nil
        }
        if let domain = account.transferDomain { return R25Transfer.region(ofDomain: domain) == account.region }
        return true
    }
}

/// The only test seam; unit tests use a synthetic in-memory item, not real credentials.
protocol R25VaultStorage: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

private struct R25KeychainVaultStorage: R25VaultStorage {
    // No explicit access group: use the host app’s default Keychain access group.
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.openminis.Minis.r25.accounts",
            kSecAttrAccount as String: "snapshot",
            kSecAttrSynchronizable as String: false
        ]
    }

    func read() throws -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw R25Vault.Failure.keychain(status) }
        guard let payload = value as? Data else { throw R25Vault.Failure.damagedSnapshot }
        return payload
    }

    func write(_ data: Data) throws {
        let updates: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw R25Vault.Failure.keychain(status) }
        var entry = query
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        entry[kSecValueData as String] = data
        let addStatus = SecItemAdd(entry as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw R25Vault.Failure.keychain(addStatus) }
    }
}
