import CoreFoundation
import Foundation

/// The DSH WorkBuddy user-export format. No filesystem, network, or vault access.
enum R25Transfer {
    static let maximumFileBytes = 4 * 1024 * 1024
    private static let maximumRecords = 1_000

    enum Failure: LocalizedError, Equatable {
        case fileTooLarge, invalidDocument, invalidRecord(Int), tooManyRecords
        case noImportableAccounts, noExportableAccounts, invalidSelection

        var errorDescription: String? {
            switch self {
            case .fileTooLarge: return String(localized: "The transfer file is too large.")
            case .invalidDocument: return String(localized: "This is not a valid DSH account transfer file.")
            case let .invalidRecord(number): return String(localized: "Transfer item \(number) is not an account record.")
            case .tooManyRecords: return String(localized: "The transfer file contains too many records.")
            case .noImportableAccounts: return String(localized: "No accounts with a recognized issuer and usable credentials were found.")
            case .noExportableAccounts: return String(localized: "Select at least one transferable account. API keys cannot be exported.")
            case .invalidSelection: return String(localized: "One or more selected accounts cannot be exported safely.")
            }
        }
    }

    struct Preview: Identifiable, Equatable, Sendable {
        let id: String
        let region: R25Region
        let label: String
        let expiresAt: Date?
        let replacesExisting: Bool
    }

    struct ImportPreview: Equatable, Sendable {
        let accounts: [Preview]
        let skipped: Int
        let duplicates: Int
    }

    /// A local preview, not a sign-in. Only the selected, previously unseen records are eligible for insertion.
    struct NewImport: Sendable {
        let preview: ImportPreview
        private let candidates: [R25Account]

        func selected(_ ids: Set<String>) -> [R25Account] {
            candidates.filter { ids.contains($0.id) }
        }

        fileprivate init(preview: ImportPreview, candidates: [R25Account]) {
            self.preview = preview
            self.candidates = candidates
        }

    }

    static func decode(_ data: Data) throws -> [R25Account] {
        try parse(data).accounts
    }

    static func preview(_ data: Data, existing: [R25Account] = []) throws -> [Preview] {
        try inspectImport(data, existing: existing).accounts
    }

    static func inspectImport(_ data: Data, existing: [R25Account] = []) throws -> ImportPreview {
        let parsed = try parse(data)
        return ImportPreview(
            accounts: preview(accounts: parsed.accounts, existing: existing),
            skipped: parsed.skipped, duplicates: parsed.duplicates
        )
    }

    static func prepareNewImport(_ data: Data, existing: [R25Account], region: R25Region?) throws -> NewImport {
        let parsed = try parse(data)
        let accounts = parsed.accounts.filter { region == nil || $0.region == region }
        let rows = preview(accounts: accounts, existing: existing)
        let eligible = Set(rows.filter { !$0.replacesExisting }.map(\.id))
        return NewImport(
            preview: ImportPreview(accounts: rows, skipped: parsed.skipped, duplicates: parsed.duplicates),
            candidates: accounts.filter { !$0.isAPIKey && eligible.contains($0.id) }
        )
    }

    static func preview(accounts: [R25Account], existing: [R25Account] = []) -> [Preview] {
        let incumbentIDs = Set(existing.map { $0.id })
        return accounts.map { account in
            Preview(id: account.id, region: account.region, label: previewLabel(account),
                    expiresAt: account.expiresAt, replacesExisting: incumbentIDs.contains(account.id))
        }
    }

    /// Receives only the accounts explicitly selected by the user. This file is PLAINTEXT.
    /// No vault lookup; API keys are not transferable even if a caller accidentally includes one.
    static func encode(_ accounts: [R25Account]) throws -> Data {
        let transferable = accounts.filter { !$0.isAPIKey }
        guard !transferable.isEmpty else { throw Failure.noExportableAccounts }
        guard transferable.count <= maximumRecords else { throw Failure.tooManyRecords }
        var records: [[String: Any]] = []
        for account in unique(transferable) {
            guard account.id == R25Account.identifier(region: account.region, uid: account.uid),
                  R25Account.validUID(account.uid), R25Account.validToken(account.accessToken),
                  account.refreshToken.map(R25Account.validToken) ?? true,
                  let domain = account.transferDomain, region(ofDomain: domain) == account.region else {
                throw Failure.invalidSelection
            }
            let expires = try milliseconds(account.expiresAt)
            let refreshExpires = try milliseconds(account.transferRefreshExpiresAt)
            var record: [String: Any] = ["uid": account.uid, "access_token": account.accessToken, "domain": domain]
            var auth: [String: Any] = ["accessToken": account.accessToken, "refreshToken": account.refreshToken ?? "", "domain": domain, "expiresAt": (expires ?? 0) / 1_000]
            var identity: [String: Any] = ["uid": account.uid]
            if let nickname = exportLabel(account.label) {
                record["nickname"] = nickname
                identity["nickname"] = nickname
            }
            if let refresh = account.refreshToken { record["refresh_token"] = refresh }
            if let expires { record["expiresAt"] = expires }
            if let refreshExpires {
                record["refreshExpiresAt"] = refreshExpires
                auth["refreshExpiresAt"] = refreshExpires / 1_000
            }
            if let uin = account.transferUIN, R25Account.validUID(uin) { identity["uin"] = uin }
            if let org = R25Account.organization(account.enterpriseID) { identity["enterpriseId"] = org }
            record["auth_raw"] = ["auth": auth, "account": identity]
            records.append(record)
        }
        let result: Data
        do { result = try JSONSerialization.data(withJSONObject: ["accounts": records], options: [.prettyPrinted, .sortedKeys]) }
        catch { throw Failure.invalidSelection }
        guard result.count <= maximumFileBytes else { throw Failure.fileTooLarge }
        return result
    }

    // Exact migration issuers only; never trust the supplied domain as a request URL.
    static func region(ofDomain domain: String) -> R25Region? {
        let lowered = domain.lowercased()
        let host = (lowered.hasPrefix("https://") ? String(lowered.dropFirst(8)) : lowered)
        let authority = host.hasSuffix("/") ? String(host.dropLast()) : host
        switch authority {
        case "copilot.tencent.com", "wb.tencentbuddy.com", "codebuddy.cn", "www.codebuddy.cn", "workbuddy.cn", "www.workbuddy.cn": return .cn
        case "workbuddy.ai", "www.workbuddy.ai", "codebuddy.ai", "www.codebuddy.ai": return .global
        default: return nil
        }
    }

    static func parse(_ data: Data) throws -> (accounts: [R25Account], skipped: Int, duplicates: Int) {
        guard data.count <= maximumFileBytes else { throw Failure.fileTooLarge }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw Failure.invalidDocument } // Never surface raw JSON or Foundation errors.
        guard let records = records(in: object) else { throw Failure.invalidDocument }
        guard records.count <= maximumRecords else { throw Failure.tooManyRecords }
        var candidates: [R25Account] = []
        for (offset, value) in records.enumerated() {
            guard let record = value as? [String: Any] else { throw Failure.invalidRecord(offset + 1) }
            if let candidate = account(in: record) { candidates.append(candidate) }
        }
        guard records.isEmpty || !candidates.isEmpty else { throw Failure.noImportableAccounts }
        let accounts = unique(candidates)
        return (accounts, records.count - candidates.count, candidates.count - accounts.count)
    }

    private static func records(in value: Any, allowNested: Bool = true) -> [Any]? {
        if let array = value as? [Any] { return array }
        guard let wrapper = value as? [String: Any] else { return nil }
        for key in ["accounts", "data", "records"] {
            if let array = wrapper[key] as? [Any] { return array }
        }
        if allowNested {
            for key in ["data", "result"] {
                if let child = wrapper[key], let array = records(in: child, allowNested: false) { return array }
            }
        }
        return nil
    }

    private static func account(in record: [String: Any]) -> R25Account? {
        // DSH only accepts top-level credentials; never mine secrets from auth_raw or other snapshots.
        guard !["api_key", "apiKey"].contains(where: { record[$0] != nil }),
              !["isAPIKey", "isApiKey", "is_api_key"].contains(where: { (record[$0] as? Bool) == true }),
              let token = record["access_token"] as? String, R25Account.validToken(token),
              let uid = identifier(in: record["uid"]),
              let domain = record["domain"] as? String, let region = region(ofDomain: domain) else { return nil }
        if let explicitRegion = record["region"], (explicitRegion as? String) != region.rawValue { return nil }
        let refresh: String?
        if let rawRefresh = record["refresh_token"], !(rawRefresh is NSNull) {
            guard let value = rawRefresh as? String, value.isEmpty || R25Account.validToken(value) else { return nil }
            refresh = value.isEmpty ? nil : value
        } else { refresh = nil }
        let raw = record["auth_raw"] as? [String: Any]
        let rawIdentity = (raw?["account"] as? [String: Any]) ?? raw
        var account = R25Account(region: region, uid: uid, label: exportLabel(record["nickname"] as? String) ?? "",
                                 accessToken: token, refreshToken: refresh, expiresAt: date(record["expiresAt"]), isAPIKey: false)
        account.transferDomain = domain
        if region == .global, identifier(in: rawIdentity?["uid"]) == account.uid {
            account.enterpriseID = R25Account.organization(identifier(in: rawIdentity?["enterpriseId"]))
        }
        account.transferUIN = identifier(in: rawIdentity?["uin"])
        account.transferRefreshExpiresAt = date(record["refreshExpiresAt"])
        account.label = previewLabel(account)
        return account
    }

    private static func unique(_ accounts: [R25Account]) -> [R25Account] {
        var position: [String: Int] = [:]
        var output: [R25Account] = []
        for account in accounts {
            if let index = position[account.id] { output[index] = account }
            else { position[account.id] = output.count; output.append(account) }
        }
        return output
    }

    private static func identifier(in value: Any?) -> String? {
        let string: String
        if let text = value as? String { string = text }
        else if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                (0...9_007_199_254_740_991).contains(n.doubleValue),
                n.doubleValue.rounded(.towardZero) == n.doubleValue { string = String(n.int64Value) }
        else { return nil }
        let normalized = R25Account.normalizedUID(string)
        return R25Account.validUID(normalized) ? normalized : nil
    }

    private static func date(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > 0, number.doubleValue <= 8_640_000_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: number.doubleValue / 1_000)
    }

    private static func milliseconds(_ date: Date?) throws -> Int64? {
        guard let date else { return nil }
        let value = (date.timeIntervalSince1970 * 1_000).rounded()
        guard value.isFinite, value > 0, value <= 8_640_000_000_000_000 else { throw Failure.invalidSelection }
        return Int64(value)
    }

    private static func exportLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars.lazy.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }.prefix(64)
        let safe = String(String.UnicodeScalarView(Array(scalars))).trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? nil : safe
    }

    private static func previewLabel(_ account: R25Account) -> String {
        let fallback = String(localized: "WorkBuddy account") + " · " + String(account.id.prefix(8))
        guard let safe = exportLabel(account.label) else { return fallback }
        // Never return known token material or raw identifiers copied into a nickname.
        for secret in [account.accessToken, account.refreshToken, account.uid, account.transferUIN].compactMap({ $0 }) where !secret.isEmpty {
            if account.label.contains(secret) || safe.contains(secret) { return fallback }
        }
        return safe
    }
}
