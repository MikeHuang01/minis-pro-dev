import Foundation

// MARK: - D4 · Backup message record (versioned DTO + field policy)
//
// The backup package used to serialize `RawMessage` straight through for the
// `data/messages*.jsonl` stream. Two fidelity gaps fell out of that:
//
//   1. `RawMessage` has no field for a message's MODIFICATION time. The DB has
//      always carried `messages.updated_at` (bumped on every in-place edit),
//      but `loadMessages` never selects it, so the exporter wrote rows whose
//      only timestamp was `createdAt`. The importer then used `createdAt` as
//      the merge ("is the local copy newer?") key — meaning an edit made inside
//      the same second as creation was invisible to a later restore.
//   2. `error_info` and `reasoning_echo` are DEVICE-LOCAL columns that were
//      never part of the wire shape, and the restore SQL never wrote them. The
//      old `INSERT OR REPLACE` would therefore have blanked a local
//      `reasoning_echo` (a column it did not list) while leaving `error_info`
//      alone only by accident.
//
// This DTO fixes both explicitly:
//
//   * It is the SAME wire shape as `RawMessage` (identical key names for every
//     field `RawMessage` writes) plus one new OPTIONAL key, `updatedAtMicros`.
//     An old reader decodes the object as `RawMessage` and ignores the extra
//     key; a new reader decodes it here. Forward/backward readable, no bump to
//     `BackupFormat.current`, no in-place upgrade of a user's only package.
//   * `updatedAtMicros` is integer MICROSECONDS since the Unix epoch, rounded
//     to the nearest microsecond (`.rounded()`, ties away from zero). The DB
//     value is a `Double` REAL; microsecond resolution is ~1000× finer than the
//     old whole-second comparison and is lossless for every edit a human can
//     make inside one second. Sub-microsecond drift is the only thing rounded
//     away, and it cannot be observed through the app.
//   * A package that predates the field decodes `updatedAtMicros == nil`, and
//     ONLY then does `resolvedUpdatedAt` fall back to `createdAt`. It must
//     never fall back to "now at restore time" — that would make every restored
//     message look freshly edited and clobber a genuinely newer local copy.
//
// `error_info` is deliberately NOT a field of this DTO. It is device-local
// (a provider/network error string meaningless on another device), so a new
// export simply does not carry it; a restore leaves whatever the local row
// already has. See `ChatStore.restoreMessageForBackup`.
struct BackupMessageRecord: Codable {
    var id: String
    var sessionId: String
    var role: MessageRole
    var parts: [ContentPart]
    var createdAt: Date
    /// High-precision modification time in integer microseconds since the Unix
    /// epoch. Optional: absent on packages written before this field existed,
    /// and absent is the ONLY signal that tells a reader to fall back to
    /// `createdAt`.
    var updatedAtMicros: Int64?
    var tokenUsage: StoredTokenUsage?
    var reasoningContent: String?
    var streamInterruptCount: Int
    var sortOrder: Int
    // [T-token-attribution-snapshot] Carried so a restored package keeps the
    // model that actually produced each message. nil on packages written before
    // the columns existed.
    var modelId: String?
    var modelDisplayName: String?
    var providerType: String?
    var providerInstanceId: String?
    // [T-responses-echo-persist] The persistable reasoning head (never the
    // encrypted payload — see `ReasoningEcho.portableHeadJSON`). Restored only
    // when it validates; see `validatedReasoningEchoForRestore`.
    var reasoningEchoJSON: String?

    // MARK: Coding keys
    //
    // These MATCH `RawMessage`'s synthesized keys exactly (so an old reader
    // decodes this object as a `RawMessage`) and add `updatedAtMicros`. Any key
    // this struct doesn't know — e.g. an old package's `errorInfo` — is simply
    // ignored by the decoder.
    enum CodingKeys: String, CodingKey {
        case id
        case sessionId
        case role
        case parts
        case createdAt
        case updatedAtMicros
        case tokenUsage
        case reasoningContent
        case streamInterruptCount
        case sortOrder
        case modelId
        case modelDisplayName
        case providerType
        case providerInstanceId
        case reasoningEchoJSON
    }

    /// Hand-written so a package that lacks ANY of the newer optional keys (or
    /// `updatedAtMicros`) still decodes. `RawMessage`'s synthesized decoder
    /// would throw `keyNotFound` for the non-optional `streamInterruptCount` /
    /// `sortOrder`, which is precisely the tolerance §2.2 rule 2 promises and
    /// this DTO has to keep.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        role = try c.decode(MessageRole.self, forKey: .role)
        // Core content and its creation time are required: turning a truncated
        // record into an empty/epoch message would make a bad line look valid.
        // Only the newer optional metadata below tolerates absence.
        parts = try c.decode([ContentPart].self, forKey: .parts)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAtMicros = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMicros)
        tokenUsage = try c.decodeIfPresent(StoredTokenUsage.self, forKey: .tokenUsage)
        reasoningContent = try c.decodeIfPresent(String.self, forKey: .reasoningContent)
        streamInterruptCount = try c.decodeIfPresent(Int.self, forKey: .streamInterruptCount) ?? 0
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        modelId = try c.decodeIfPresent(String.self, forKey: .modelId)
        modelDisplayName = try c.decodeIfPresent(String.self, forKey: .modelDisplayName)
        providerType = try c.decodeIfPresent(String.self, forKey: .providerType)
        providerInstanceId = try c.decodeIfPresent(String.self, forKey: .providerInstanceId)
        reasoningEchoJSON = try c.decodeIfPresent(String.self, forKey: .reasoningEchoJSON)
    }

    init(id: String, sessionId: String, role: MessageRole, parts: [ContentPart],
         createdAt: Date, updatedAtMicros: Int64?, tokenUsage: StoredTokenUsage?,
         reasoningContent: String?, streamInterruptCount: Int, sortOrder: Int,
         modelId: String?, modelDisplayName: String?, providerType: String?,
         providerInstanceId: String?, reasoningEchoJSON: String?) {
        self.id = id
        self.sessionId = sessionId
        self.role = role
        self.parts = parts
        self.createdAt = createdAt
        self.updatedAtMicros = updatedAtMicros
        self.tokenUsage = tokenUsage
        self.reasoningContent = reasoningContent
        self.streamInterruptCount = streamInterruptCount
        self.sortOrder = sortOrder
        self.modelId = modelId
        self.modelDisplayName = modelDisplayName
        self.providerType = providerType
        self.providerInstanceId = providerInstanceId
        self.reasoningEchoJSON = reasoningEchoJSON
    }

    /// Build the export record from a loaded `RawMessage` plus the row's real
    /// `updated_at` (which `loadMessages` does not fetch — the exporter reads it
    /// through `ChatStore.loadMessagesForBackup`).
    ///
    /// `errorInfo` is intentionally dropped here: this DTO has no field for it,
    /// so a new export never carries a device-local error string.
    init(message: RawMessage, updatedAt: Date) {
        self.init(
            id: message.id,
            sessionId: message.sessionId,
            role: message.role,
            parts: message.parts,
            createdAt: message.createdAt,
            updatedAtMicros: Self.micros(from: updatedAt),
            tokenUsage: message.tokenUsage,
            reasoningContent: message.reasoningContent,
            streamInterruptCount: message.streamInterruptCount,
            sortOrder: message.sortOrder,
            modelId: message.modelId,
            modelDisplayName: message.modelDisplayName,
            providerType: message.providerType,
            providerInstanceId: message.providerInstanceId,
            reasoningEchoJSON: Self.portableEcho(message.reasoningEchoJSON))
    }
}

// MARK: - Microsecond conversion (pure, unit-testable)

extension BackupMessageRecord {
    /// Round a `Date` to integer microseconds since the Unix epoch.
    ///
    /// `.rounded()` rounds half away from zero, so the mapping is symmetric and
    /// deterministic. The only information lost is sub-microsecond drift, which
    /// no app code can observe.
    static func micros(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
    }

    static func date(fromMicros micros: Int64) -> Date {
        Date(timeIntervalSince1970: Double(micros) / 1_000_000)
    }

    /// The timestamp the restore LWW decision must use.
    ///
    /// - With `updatedAtMicros` present → that value (true modification time).
    /// - Absent (old package) → `createdAt`. NEVER `Date()`; using restore-time
    ///   "now" would make an old package overwrite a newer local edit.
    var resolvedUpdatedAt: Date {
        if let micros = updatedAtMicros { return Self.date(fromMicros: micros) }
        return createdAt
    }
}

// MARK: - reasoningEcho restore gate (pure, unit-testable)

extension BackupMessageRecord {
    private static func portableEcho(_ json: String?) -> String? {
        guard let json, let echo = ReasoningEcho(persistedJSON: json) else { return nil }
        // Preserve original head-only package bytes. Regenerate local items
        // without the opaque value or its device-specific instance binding.
        if echo.mintingInstanceId != nil || !isHeadOnly(json) { return echo.portableHeadJSON }
        return json
    }

    private static func isHeadOnly(_ json: String) -> Bool {
        // Check decoded keys too: a JSON escape can hide an encrypted field
        // from a substring-only check.
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { return false }
        return items.allSatisfy { $0["encryptedContent"] == nil && $0["encrypted_content"] == nil }
    }

    /// Decide whether the carried `reasoningEchoJSON` may be written back.
    ///
    /// The rules mirror what the provider layer already enforces at request
    /// time, so restoring an echo can never *resurrect* something unsafe:
    ///
    ///  1. Nothing to restore when the field is absent (old package) — the
    ///     caller then preserves whatever the local row already holds.
    ///  2. Reject anything that looks like a persisted ENCRYPTED payload. The
    ///     app only ever exports the id/summary head,
    ///     so `encrypted_content` in a package means a foreign/hand-edited
    ///     package and must not be trusted back into the DB.
    ///  3. Reject anything that does not parse as a `ReasoningEcho` head. That
    ///     rejects payloads produced by a protocol this build doesn't know.
    ///
    /// When it passes, the returned JSON is the ORIGINAL string (byte-identical)
    /// so a same-build round-trip is lossless. The provider layer separately
    /// drops the echo at replay time unless the minting `upstreamIdentity`
    /// matches the current one, so cross-provider safety is not this function's
    /// job — this one only keeps stray or encrypted bytes out of the row.
    static func validatedReasoningEchoForRestore(_ json: String?) -> String? {
        guard let json, !json.isEmpty else { return nil }
        // (2) Never restore a persisted encrypted payload.
        if json.contains("encrypted_content") || json.contains("encryptedContent") {
            return nil
        }
        // (3) Must parse under the current protocol.
        guard isHeadOnly(json), let echo = ReasoningEcho(persistedJSON: json),
              echo.mintingInstanceId == nil else { return nil }
        return json
    }
}
