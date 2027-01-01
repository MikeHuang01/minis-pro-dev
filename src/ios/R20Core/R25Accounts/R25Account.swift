import CryptoKit
import Foundation

enum R25Region: String, Codable, CaseIterable, Sendable {
    case cn, global
}

/// Native account. Codable is for the local Keychain payload, not a file transfer.
struct R25Account: Codable, Identifiable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let id: String
    var region: R25Region
    var uid: String
    var label: String
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var isAPIKey: Bool

    // Preserve only the public transfer schema fields needed to round-trip an OAuth account.
    // Global issuers are not interchangeable. Never derive an endpoint from arbitrary input.
    // Local-only generation. Never derived from a credential or included in transfer files.
    var authorizationVersion: UUID?
    var webAuthorized: Bool? = nil
    var transferDomain: String?
    var transferUIN: String?
    var enterpriseID: String?
    var transferRefreshExpiresAt: Date?

    init(region: R25Region, uid: String, label: String, accessToken: String, refreshToken: String?, expiresAt: Date?, isAPIKey: Bool) {
        self.region = region
        self.uid = Self.normalizedUID(uid)
        self.id = Self.identifier(region: region, uid: self.uid)
        self.label = label
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.isAPIKey = isAPIKey
    }

    // Derive id again on decode; a document cannot supply or spoof it.
    private enum CodingKeys: String, CodingKey {
        case region, uid, label, accessToken, refreshToken, expiresAt, isAPIKey
        case transferDomain, transferUIN, transferRefreshExpiresAt, webAuthorized, enterpriseID, authorizationVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            region: c.decode(R25Region.self, forKey: .region),
            uid: c.decode(String.self, forKey: .uid),
            label: c.decode(String.self, forKey: .label),
            accessToken: c.decode(String.self, forKey: .accessToken),
            refreshToken: c.decodeIfPresent(String.self, forKey: .refreshToken),
            expiresAt: c.decodeIfPresent(Date.self, forKey: .expiresAt),
            isAPIKey: c.decode(Bool.self, forKey: .isAPIKey)
        )
        authorizationVersion = try c.decodeIfPresent(UUID.self, forKey: .authorizationVersion)
        webAuthorized = try c.decodeIfPresent(Bool.self, forKey: .webAuthorized)
        transferDomain = try c.decodeIfPresent(String.self, forKey: .transferDomain)
        enterpriseID = Self.organization(try c.decodeIfPresent(String.self, forKey: .enterpriseID))
        transferUIN = try c.decodeIfPresent(String.self, forKey: .transferUIN)
        transferRefreshExpiresAt = try c.decodeIfPresent(Date.self, forKey: .transferRefreshExpiresAt)
    }

    /// Optional account metadata, not part of the stable identity or a routing destination.
    static func organization(_ raw: String?) -> String? {
        guard let raw, (1...128).contains(raw.utf8.count), raw.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 95].contains($0)
        }) else { return nil }
        return raw
    }

    // Compare only in memory. An alias edit is not a change of authorization.
    func matchesAuthorization(of other: R25Account) -> Bool {
        id == other.id && uid == other.uid && region == other.region && isAPIKey == other.isAPIKey &&
        authorizationVersion == other.authorizationVersion && transferDomain == other.transferDomain &&
        enterpriseID == other.enterpriseID && expiresAt == other.expiresAt &&
        accessToken == other.accessToken && refreshToken == other.refreshToken
    }

    static func normalizedUID(_ uid: String) -> String {
        uid.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    static func identifier(region: R25Region, uid: String) -> String {
        let input = Data(("minis-r25-account:" + region.rawValue + ":" + normalizedUID(uid)).utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// Bearer values are deliberately opaque, but cannot contain whitespace or header controls.
    static func validToken(_ string: String) -> Bool {
        !string.isEmpty && string.utf8.count <= 16_384 && string.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    static func validUID(_ string: String) -> Bool {
        !string.isEmpty && string.utf8.count <= 512 && !string.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }
    }

    // Do not allow printable/debug summaries to accidentally disclose a copied token or a UID.
    var description: String { "R25Account(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>(), displayStyle: .struct) }
}
