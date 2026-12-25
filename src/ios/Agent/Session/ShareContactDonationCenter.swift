import Foundation
import Intents
import UIKit

// BEGIN ShareContactDonationPolicy
/// Pure, Foundation-only share-sheet donation bookkeeping. Kept in one
/// marker-delimited block so the standalone harness can compile and execute
/// the shipping policy without Intents/UIKit.
///
/// Privacy: the ledger persists only opaque owned interaction identifiers and
/// a SHA-256 identity hash. The raw Soul name/icon signature is never written
/// to the new ledger and the legacy plaintext marker is removed on migration.
/// Safety: every identifier is checked against this center's own namespace
/// before it can ever be passed to `INInteraction.delete(with:)`, so corrupt
/// or unrelated defaults can never make us delete another app/contact's
/// donations; no blanket delete-all exists.
enum ShareContactDonationPolicy {
    static let identifierPrefix = "minis.soul.share-contact."
    static let ledgerKey = "soul.shareContactDonation.ledger.v2"
    static let legacySignatureKey = "soul.shareContactDonation.signature.v1"
    static let legacyIdentifiersKey = "soul.shareContactDonation.identifiers.v1"

    /// One revocable donation record. `identityHash` is nil only for a
    /// pre-R19.6 tracked UUID whose original identity was never hashed.
    struct Record: Codable, Equatable, Sendable {
        var identifier: String
        var identityHash: String?
        var isLegacy: Bool

        init(identifier: String, identityHash: String? = nil, isLegacy: Bool = false) {
            self.identifier = identifier
            self.identityHash = identityHash
            self.isLegacy = isLegacy
        }
    }

    struct Donation: Equatable, Sendable {
        var identifier: String
        var identityHash: String
        /// True when no record for this stable identifier existed before this
        /// plan. A failed hand-off removes exactly this new record; when an
        /// older record shared the id it is restored instead.
        var isNew: Bool
    }

    struct Plan: Equatable, Sendable {
        var records: [Record]
        var deleteIdentifiers: [String]
        var donation: Donation?
    }

    // MARK: - Stable private identity hash

    /// Deterministic identifier namespace for one Soul identity signature.
    /// Same name/icon => same stable hash and identifier across launches;
    /// different identity => different hash. Domain-separated so the hash is
    /// not reusable as a raw signature digest elsewhere.
    static func identityHash(signature: String) -> String {
        sha256Hex("minis.soul.identity.v2|" + signature)
    }

    static func identifier(forIdentityHash hash: String) -> String {
        identifierPrefix + hash
    }

    static func isValidHash(_ hash: String) -> Bool {
        let bytes = Array(hash.utf8)
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Only identifiers created by this center's own prefix + hex/UUID form
    /// are ever retained or deleted. Anything else (another contact, another
    /// feature, arbitrary string in corrupted defaults) is rejected.
    static func isOwnedIdentifier(_ identifier: String) -> Bool {
        guard identifier.hasPrefix(identifierPrefix) else { return false }
        let suffix = Array(identifier.dropFirst(identifierPrefix.count).utf8)
        guard suffix.count >= 16, suffix.count <= 80 else { return false }
        return suffix.allSatisfy { byte in
            (byte >= 48 && byte <= 57)       // 0-9
                || (byte >= 97 && byte <= 102) // a-f
                || (byte >= 65 && byte <= 70)  // A-F (legacy UUID().uuidString)
                || byte == 45                  // - (legacy UUID separators)
        }
    }

    static func ownedIdentifiers(_ identifiers: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in identifiers {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isOwnedIdentifier(id), seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    // MARK: - Ledger migration

    static func sanitizedRecords(_ records: [Record]) -> [Record] {
        var out: [Record] = []
        for raw in records {
            guard isOwnedIdentifier(raw.identifier) else { continue }
            let hash = raw.identityHash.flatMap { isValidHash($0) ? $0 : nil }
            let record = Record(identifier: raw.identifier, identityHash: hash,
                                isLegacy: raw.isLegacy && hash != nil)
            if let index = out.firstIndex(where: { $0.identifier == record.identifier }) {
                // Prefer an active record; fill a missing identity hash when a
                // later duplicate knows which identity the id belongs to.
                if out[index].isLegacy && !record.isLegacy {
                    out[index] = record
                } else if out[index].identityHash == nil, let filled = record.identityHash {
                    out[index].identityHash = filled
                }
            } else {
                out.append(record)
            }
        }
        return out.sorted { $0.identifier < $1.identifier }
    }

    /// Fold R19.5 bookkeeping into the revocable v2 ledger:
    ///  - old tracked identifiers (prefix + UUID) become exact active records;
    ///  - an old plaintext signature with no id (the residual case) becomes a
    ///    deterministic legacy record keyed by the stable identity hash, so
    ///    it is revocable by that exact owned identifier and never by a
    ///    blanket delete;
    ///  - foreign/malformed identifiers are dropped without being deleted.
    static func migrate(records: [Record], legacySignature: String?,
                        legacyIdentifiers: [String]) -> [Record] {
        var out = sanitizedRecords(records)
        if let signature = legacySignature, !signature.isEmpty {
            let hash = identityHash(signature: signature)
            let stable = identifier(forIdentityHash: hash)
            if let index = out.firstIndex(where: { $0.identifier == stable }) {
                if out[index].identityHash == nil { out[index].identityHash = hash }
            } else {
                out.append(Record(identifier: stable, identityHash: hash, isLegacy: true))
            }
        }
        for raw in legacyIdentifiers {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isOwnedIdentifier(id), !out.contains(where: { $0.identifier == id }) else { continue }
            out.append(Record(identifier: id, identityHash: nil, isLegacy: false))
        }
        return out.sorted { $0.identifier < $1.identifier }
    }

    // MARK: - Plans

    /// Compute the next ledger state, exact deletion list and optional new
    /// donation identifier. The returned records already include the active
    /// record that must be persisted BEFORE `INInteraction.donate` runs.
    static func plan(enabled: Bool, identityHash: String, records: [Record]) -> Plan {
        let sanitized = sanitizedRecords(records)
        guard isValidHash(identityHash) else {
            // Unknown identity: never donate and never delete on a guess.
            return Plan(records: sanitized, deleteIdentifiers: [], donation: nil)
        }
        let stable = identifier(forIdentityHash: identityHash)
        if !enabled {
            return Plan(records: sanitized,
                        deleteIdentifiers: sanitized.map(\.identifier),
                        donation: nil)
        }
        let previousSame = sanitized.first(where: { $0.identifier == stable })
        let alreadyActive = previousSame != nil && !previousSame!.isLegacy
            && previousSame!.identityHash == identityHash
        let others = sanitized.filter { $0.identifier != stable }.map(\.identifier)
        var next = sanitized.filter { $0.identifier != stable }
        next.append(Record(identifier: stable, identityHash: identityHash, isLegacy: false))
        next.sort { $0.identifier < $1.identifier }

        let donation: Donation? = alreadyActive ? nil : Donation(
            identifier: stable,
            identityHash: identityHash,
            isNew: previousSame == nil || previousSame!.isLegacy
        )
        return Plan(records: next, deleteIdentifiers: others, donation: donation)
    }

    /// Delete completion removed exactly the owned identifiers reported as
    /// deleted; on error the caller simply keeps the prior records for retry.
    static func completeDeletion(records: [Record], identifiers: [String]) -> [Record] {
        let deleted = Set(ownedIdentifiers(identifiers))
        return sanitizedRecords(records).filter { !deleted.contains($0.identifier) }
    }

    /// Donation hand-off failed: forget the new record (or restore the prior
    /// legacy/active record with the same stable id). Other records removed
    /// concurrently by a successful deletion stay removed.
    static func donationFailed(records: [Record], identifier: String,
                               previous: [Record]) -> [Record] {
        var out = sanitizedRecords(records)
        guard isOwnedIdentifier(identifier) else { return out }
        if let prior = previous.first(where: { $0.identifier == identifier }) {
            if let index = out.firstIndex(where: { $0.identifier == identifier }) {
                out[index] = prior
            } else {
                out.append(prior)
            }
        } else {
            out.removeAll { $0.identifier == identifier }
        }
        return out.sorted { $0.identifier < $1.identifier }
    }

    // MARK: - Ledger codec

    static func encodeLedger(_ records: [Record]) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(sanitizedRecords(records))
    }

    static func decodeLedger(_ data: Data?) -> [Record] {
        guard let data,
              let decoded = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return sanitizedRecords(decoded)
    }

    // MARK: - SHA-256 (Foundation-only, deterministic on every platform)

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    static func sha256Hex(_ message: String) -> String {
        let digest = sha256(Array(message.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func rotr(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }

    private static func sha256(_ message: [UInt8]) -> [UInt8] {
        var data = message
        let bitLength = UInt64(message.count) * 8
        data.append(0x80)
        while data.count % 64 != 56 { data.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }
        var hash: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: data.count, by: 64) {
            for i in 0..<16 {
                let base = chunk + i * 4
                w[i] = (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
                    | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            hash[0] = hash[0] &+ a; hash[1] = hash[1] &+ b
            hash[2] = hash[2] &+ c; hash[3] = hash[3] &+ d
            hash[4] = hash[4] &+ e; hash[5] = hash[5] &+ f
            hash[6] = hash[6] &+ g; hash[7] = hash[7] &+ h
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in hash {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }
}
// END ShareContactDonationPolicy

/// Donates the assistant's Soul identity for iOS share-sheet contact ranking.
/// Uses assistant metadata (not the user's profile). Each donation uses a
/// deterministic identifier derived from a SHA-256 hash of the identity and
/// the opaque hash ledger is persisted BEFORE `donate` hands off. Disabling
/// calls `INInteraction.delete(with:)` only for exact identifiers recorded by
/// this center; legacy plaintext/uuid bookkeeping is migrated into that same
/// ledger instead of a blanket delete, so unrelated contacts are never swept.
final class ShareContactDonationCenter {
    static let shared = ShareContactDonationCenter()
    private init() {}

    private static let ledgerLock = NSLock()
    private static let enableKey = "soul.shareSheetContact"

    /// Callable from any thread; the Intents work hops to the main actor
    /// because `SoulStore.cachedMetadata` and the UIKit image renderer are
    /// main-actor state.
    func donateIfEnabled() {
        Task { @MainActor in self.performDonationIfEnabled() }
    }

    @MainActor
    private func performDonationIfEnabled() {
        let defaults = UserDefaults(suiteName: "group.com.openminis.app") ?? .standard
        let enabled = defaults.object(forKey: Self.enableKey) == nil
            || defaults.bool(forKey: Self.enableKey)
        // Migrate old R19.5 plaintext signature and tracked UUIDs into the
        // hash/uuid ledger first, so a crash cannot lose the only record and
        // disabling never needs a blanket delete.
        Self.migrateLegacyBookkeeping(defaults: defaults)
        guard enabled else {
            applyPlan(enabled: false, identityHash: "", metadata: nil, defaults: defaults)
            return
        }
        let metadata = SoulStore.cachedMetadata
        let signature = "\(metadata.name)|\(metadata.icon.prefix(48))"
        let hash = ShareContactDonationPolicy.identityHash(signature: signature)
        applyPlan(enabled: true, identityHash: hash, metadata: metadata, defaults: defaults)
    }

    @MainActor
    private func applyPlan(enabled: Bool, identityHash: String, metadata: SoulMetadata?,
                           defaults: UserDefaults) {
        let (before, plan) = Self.persistPlan(enabled: enabled, identityHash: identityHash,
                                              defaults: defaults)
        if !plan.deleteIdentifiers.isEmpty {
            Self.delete(identifiers: plan.deleteIdentifiers, defaults: defaults)
        }
        guard enabled, let metadata, let donation = plan.donation else { return }
        let displayName = metadata.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Minis" : metadata.name
        var nameComponents = PersonNameComponents()
        nameComponents.givenName = displayName
        nameComponents.nickname = displayName
        let person = INPerson(personHandle: INPersonHandle(value: "minis", type: .unknown),
                              nameComponents: nameComponents, displayName: displayName,
                              image: heroImage(metadata.icon), contactIdentifier: "minis",
                              customIdentifier: "minis")
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText,
                                         content: nil, speakableGroupName: nil,
                                         conversationIdentifier: "minis-share", serviceName: nil, sender: nil)
        // The ledger record (identifier + identity hash, no raw name/icon) is
        // already persisted above before this hand-off. On failure forget the
        // new record so the next active/enable pass retries; older records
        // that were already scheduled for deletion stay as they were.
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.identifier = donation.identifier
        interaction.donate { error in
            guard error != nil else { return }
            Self.updateLedger(defaults: defaults) { records in
                ShareContactDonationPolicy.donationFailed(
                    records: records, identifier: donation.identifier, previous: before
                )
            }
        }
    }

    // MARK: - Opaque ledger persistence

    private static func loadLedgerLocked(_ defaults: UserDefaults) -> [ShareContactDonationPolicy.Record] {
        ShareContactDonationPolicy.decodeLedger(defaults.data(forKey: ShareContactDonationPolicy.ledgerKey))
    }

    private static func saveLedgerLocked(_ records: [ShareContactDonationPolicy.Record],
                                         defaults: UserDefaults) {
        let sanitized = ShareContactDonationPolicy.sanitizedRecords(records)
        if sanitized.isEmpty {
            if defaults.object(forKey: ShareContactDonationPolicy.ledgerKey) != nil {
                defaults.removeObject(forKey: ShareContactDonationPolicy.ledgerKey)
            }
            return
        }
        if let data = ShareContactDonationPolicy.encodeLedger(sanitized) {
            defaults.set(data, forKey: ShareContactDonationPolicy.ledgerKey)
        }
    }

    private static func updateLedger(defaults: UserDefaults,
                                     _ mutate: ([ShareContactDonationPolicy.Record]) -> [ShareContactDonationPolicy.Record]) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        let before = loadLedgerLocked(defaults)
        let after = ShareContactDonationPolicy.sanitizedRecords(mutate(before))
        if after != before { saveLedgerLocked(after, defaults: defaults) }
    }

    /// Persist the planned ledger before any delete/donate side effect. The
    /// previous records are returned for exact donation-failure rollback.
    private static func persistPlan(enabled: Bool, identityHash: String, defaults: UserDefaults)
        -> (before: [ShareContactDonationPolicy.Record], plan: ShareContactDonationPolicy.Plan) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        let before = loadLedgerLocked(defaults)
        let plan = ShareContactDonationPolicy.plan(enabled: enabled,
                                                    identityHash: identityHash,
                                                    records: before)
        if plan.records != before { saveLedgerLocked(plan.records, defaults: defaults) }
        return (before, plan)
    }

    /// Migrate R19.5 state under the same lock as every later ledger change.
    /// The v2 ledger is saved before the old plaintext signature / raw id
    /// array keys are removed; a crash in between simply re-runs migration
    /// idempotently on the next pass.
    private static func migrateLegacyBookkeeping(defaults: UserDefaults) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        let hasLegacySignature = defaults.object(forKey: ShareContactDonationPolicy.legacySignatureKey) != nil
        let hasLegacyIdentifiers = defaults.object(forKey: ShareContactDonationPolicy.legacyIdentifiersKey) != nil
        guard hasLegacySignature || hasLegacyIdentifiers else { return }
        let stored = loadLedgerLocked(defaults)
        let legacySignature = defaults.string(forKey: ShareContactDonationPolicy.legacySignatureKey)
        let legacyIdentifiers = defaults.stringArray(forKey: ShareContactDonationPolicy.legacyIdentifiersKey) ?? []
        let migrated = ShareContactDonationPolicy.migrate(
            records: stored, legacySignature: legacySignature,
            legacyIdentifiers: legacyIdentifiers
        )
        saveLedgerLocked(migrated, defaults: defaults)
        if hasLegacySignature { defaults.removeObject(forKey: ShareContactDonationPolicy.legacySignatureKey) }
        if hasLegacyIdentifiers { defaults.removeObject(forKey: ShareContactDonationPolicy.legacyIdentifiersKey) }
    }

    /// Delete only recorded, owned identifiers. The list stays in the ledger
    /// on error so the next active/disable pass retries the exact same ids.
    private static func delete(identifiers: [String], defaults: UserDefaults) {
        let owned = ShareContactDonationPolicy.ownedIdentifiers(identifiers)
        guard !owned.isEmpty else { return }
        INInteraction.delete(with: owned) { error in
            guard error == nil else { return }
            updateLedger(defaults: defaults) { records in
                ShareContactDonationPolicy.completeDeletion(records: records, identifiers: owned)
            }
        }
    }

    @MainActor
    private func heroImage(_ icon: String) -> INImage? {
        if let image = SoulIconImage.decode(icon), let data = image.pngData() {
            return INImage(imageData: data)
        }
        // Emoji avatars are short UTF-8 strings, not PNG bytes. Render them
        // so the suggested contact uses the same avatar as Soul settings.
        guard !icon.isEmpty else { return nil }
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 68)
            ]
            let text = icon as NSString
            let bounds = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (size.width - bounds.width) / 2,
                                  y: (size.height - bounds.height) / 2),
                      withAttributes: attributes)
        }
        guard let data = image.pngData() else { return nil }
        return INImage(imageData: data)
    }
}
