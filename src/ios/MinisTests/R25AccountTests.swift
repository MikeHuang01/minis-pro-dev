import Security
import XCTest
@testable import Minis

final class R25AccountTests: XCTestCase {
    @MainActor
    func testChatFailureFollowsOnlyTheFailedAuthorization() async throws {
        let suite = "R32.health." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let health = R32AccountHealth(defaults: prefs)
        let vault = R25Vault(storage: R25MemoryStorage())
        let row = R25Account(region: .cn, uid: "fixture-health", label: "Synthetic alias",
                             accessToken: "synthetic-access", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        try await vault.save([row])
        let (current, ticket) = try await vault.accountForSend(row.id)
        for failure in [R25Buddy.Failure.badRequest(400), .network, .rateLimited, .rejected, .timedOut] {
            health.record(failure, ticket: ticket)
            XCTAssertNil(health.incident(for: current))
        }
        health.record(.unauthorized, ticket: ticket)
        XCTAssertNotNil(R32AccountHealth(defaults: prefs).incident(for: current))
        var replacement = current
        replacement.authorizationVersion = UUID()
        XCTAssertNil(health.incident(for: replacement))
        let other = R25Account(region: .global, uid: row.uid, label: "Other", accessToken: "synthetic-other",
                               refreshToken: nil, expiresAt: nil, isAPIKey: false)
        XCTAssertNil(health.incident(for: other))
        health.clear(current.id, started: ticket.started.addingTimeInterval(-1))
        XCTAssertNotNil(health.incident(for: current))
        health.clear(current.id, started: ticket.started.addingTimeInterval(1))
        health.record(.expired, ticket: ticket)
        XCTAssertNil(health.incident(for: current))
        XCTAssertNil(R32AccountHealth(defaults: prefs).incident(for: current))
    }

    func testQueuedAuthorizationIsRevalidatedBeforeTransport() async throws {
        let vault = R25Vault(storage: R25MemoryStorage())
        let deadline = Date().addingTimeInterval(3600)
        let account = R25Account(region: .cn, uid: "synthetic-queue", label: "Example",
                                 accessToken: "synthetic-access", refreshToken: nil, expiresAt: deadline, isAPIKey: false)
        try await vault.save([account])
        let (_, ticket) = try await vault.accountForSend(account.id)
        try await vault.validateSend(ticket)
        try await vault.rename(id: account.id, label: "Updated")
        try await vault.validateSend(ticket)
        do {
            try await vault.validateSend(ticket, now: deadline.addingTimeInterval(1))
            XCTFail("An expired request must not reach the transport")
        } catch { XCTAssertEqual(error as? R25Buddy.Failure, .expired) }
        try await vault.replaceExisting(account)
        do {
            try await vault.validateSend(ticket)
            XCTFail("Reauthorization must cancel a queued request even for the same identity")
        } catch { XCTAssertTrue(error is CancellationError) }
        let (_, renewed) = try await vault.accountForSend(account.id)
        try await vault.remove(id: account.id)
        do {
            try await vault.validateSend(renewed)
            XCTFail("Revoked account must not send")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testPoolImportSeparatesProvidersRegionsAndExistingAccounts() throws {
        let data = Data(#"{"accounts":[{"uid":"same","domain":"codebuddy.cn","access_token":"fixture-cn"},{"uid":"same","domain":"workbuddy.ai","access_token":"fixture-global"}]}"#.utf8)
        XCTAssertThrowsError(try R27ProviderTemplate.validate(data))
        let (both, _) = try R25AccountsImportFile.decode(data, existing: [], updateID: nil, region: nil)
        XCTAssertEqual(both.count, 2)
        let (one, page) = try R25AccountsImportFile.decode(data, existing: [], updateID: nil, region: .global)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(page.accounts.map { $0.region }, [.global])
        let (newOnly, duplicate) = try R25AccountsImportFile.decode(data, existing: one, updateID: nil, region: .global)
        XCTAssertTrue(newOnly.isEmpty)
        XCTAssertTrue(duplicate.accounts.first?.replacesExisting == true)
    }

    func testTemplateDoesNotCopyProviderCredentialsOrHeaders() throws {
        let instance = ProviderInstance(id: "local-id", label: "Sample", providerType: .openAI,
            credentialType: .apiKey, customBaseURL: "https://private.invalid", appendV1Suffix: true)
        let entry = ModelEntry(providerInstanceId: instance.id, model: LLMModel(id: "m", displayName: "Example", provider: "OpenAI"),
                               overrides: ModelOverrides(customHeaders: ["Private": "not-exported"]), isCustom: true)
        let encoded = try R27ProviderTemplate.export(instance, entries: [entry])
        let text = try R27ProviderTemplate.validate(encoded)
        XCTAssertTrue(text.contains("Example"))
        for forbidden in ["private.invalid", "not-exported", "local-id", "oauthToken", "apiKey\":", "customHeaders"] {
            XCTAssertFalse(text.contains(forbidden))
        }
        XCTAssertThrowsError(try R27ProviderTemplate.validate(Data("{}".utf8)))
    }

    func testStableIdentitySeparatesRegionsAndNormalizesUID() {
        let composed = R25Account(region: .cn, uid: "ué", label: "Personal", accessToken: "synthetic-cn-token", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let decomposed = R25Account(region: .cn, uid: "ué", label: "Personal", accessToken: "different", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let global = R25Account(region: .global, uid: "ué", label: "Personal", accessToken: "synthetic-global-token", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        XCTAssertEqual(composed.id, decomposed.id)
        XCTAssertNotEqual(composed.id, global.id)
        XCTAssertFalse(composed.id.contains(composed.uid))
    }

    func testMigrationShapesPreserveRegionAndMillisecondsAndDeduplicate() throws {
        let data = Data("""
        { "accounts": [
          {"uid":"fictional-7","nickname":"Fake User","domain":"www.codebuddy.cn","access_token":"synthetic-first","refresh_token":"synthetic-refresh","expiresAt":1893456000000,"refreshExpiresAt":1893542400000},
          {"uid":"fictional-7","nickname":"Updated Fake","domain":"www.codebuddy.cn","access_token":"synthetic-updated","expiresAt":1893459600000},
          {"uid":"fictional-7","nickname":"Other Region","domain":"codebuddy.ai","access_token":"synthetic-global"},
          {"uid":"no-token","domain":"workbuddy.ai"},
          {"uid":"unknown-host","domain":"not-a-workbuddy.example","access_token":"synthetic-other"}
        ] }
        """.utf8)
        let inspected = try R25Transfer.inspectImport(data)
        XCTAssertEqual(inspected.accounts.count, 2)
        XCTAssertEqual(inspected.duplicates, 1)
        XCTAssertEqual(inspected.skipped, 2)
        XCTAssertEqual(inspected.accounts[0].region, .cn)
        XCTAssertEqual(inspected.accounts[1].region, .global)
        let accounts = try R25Transfer.decode(data)
        XCTAssertEqual(accounts[0].accessToken, "synthetic-updated")
        XCTAssertEqual(accounts[0].expiresAt, Date(timeIntervalSince1970: 1_893_459_600))
        XCTAssertEqual(accounts[0].transferDomain, "www.codebuddy.cn")
        XCTAssertEqual(accounts[0].transferRefreshExpiresAt, nil)
        XCTAssertFalse(inspected.accounts[0].label.contains("fictional-7"))
        XCTAssertFalse(inspected.accounts[0].label.contains("synthetic"))
    }

    func testNestedRecordsAndDisabledPrivateFieldsAreNotRead() throws {
        let bytes = Data("""
        {"result":{"records":[
          {"uid":"nested","domain":"workbuddy.ai","access_token":"synthetic-nested","auth_raw":{"auth":{"accessToken":"must-not-use","refreshToken":"must-not-use"},"account":{"uin":"fictional-billing-id"}}},
          {"uid":"unwanted-key","domain":"workbuddy.ai","access_token":"synthetic-key","api_key":"must-not-leak"},
          {"uid":"raw-only","domain":"workbuddy.ai","auth_raw":{"auth":{"accessToken":"must-not-use"}}}
        ]}}
        """.utf8)
        let accounts = try R25Transfer.decode(bytes)
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts.first?.accessToken, "synthetic-nested")
        XCTAssertEqual(accounts.first?.refreshToken, nil)
        XCTAssertEqual(accounts.first?.transferUIN, "fictional-billing-id")
        let exported = try R25Transfer.encode(accounts)
        XCTAssertEqual(try R25Transfer.decode(exported).first?.transferUIN, "fictional-billing-id")
        XCTAssertFalse(String(decoding: exported, as: UTF8.self).contains("must-not-use"))
    }

    func testPreviewNeverReturnsUIDOrTokenAndMarksExistingAccount() {
        var candidate = R25Account(region: .global, uid: "private-identity", label: "private-identity", accessToken: "sensitive-synthetic-value", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        candidate.transferDomain = "workbuddy.ai"
        let existing = R25Account(region: .global, uid: "private-identity", label: "Old", accessToken: "another-synthetic", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let item = R25Transfer.preview(accounts: [candidate], existing: [existing])[0]
        XCTAssertTrue(item.replacesExisting)
        XCTAssertFalse(item.label.contains(candidate.uid))
        XCTAssertFalse(item.label.contains(candidate.accessToken))
        XCTAssertFalse(String(describing: candidate).contains(candidate.accessToken))
        XCTAssertFalse(String(reflecting: candidate).contains(candidate.accessToken))
        candidate.label = "Copied token: " + candidate.accessToken
        XCTAssertFalse(R25Transfer.preview(accounts: [candidate])[0].label.contains(candidate.accessToken))
    }

    func testDedicatedAddPreviewScopesSelectionAndSkipsExistingAccounts() throws {
        let data = Data(#"{"accounts":[{"uid":"new-cn","domain":"codebuddy.cn","access_token":"synthetic-cn"},{"uid":"existing-global","domain":"workbuddy.ai","access_token":"synthetic-old"},{"uid":"new-global","domain":"workbuddy.ai","access_token":"synthetic-global"},{"uid":"unknown","domain":"unknown.example","access_token":"synthetic-unknown"}]}"#.utf8)
        let existing = R25Account(region: .global, uid: "existing-global", label: "Existing", accessToken: "synthetic-local", refreshToken: nil, expiresAt: nil, isAPIKey: false)

        let global = try R25Transfer.prepareNewImport(data, existing: [existing], region: .global)
        XCTAssertEqual(global.preview.accounts.count, 2)
        XCTAssertEqual(global.preview.skipped, 1)
        XCTAssertTrue(global.preview.accounts.first(where: { $0.id == existing.id })?.replacesExisting == true)
        XCTAssertTrue(global.selected([existing.id]).isEmpty)
        let newRow = try XCTUnwrap(global.preview.accounts.first(where: { !$0.replacesExisting }))
        XCTAssertEqual(global.selected([newRow.id]).count, 1)
        XCTAssertEqual(global.selected(Set(global.preview.accounts.map(\.id))).count, 1)

        let all = try R25Transfer.prepareNewImport(data, existing: [existing], region: nil)
        XCTAssertEqual(all.preview.accounts.count, 3)
        let importable = Set(all.preview.accounts.filter { !$0.replacesExisting }.map(\.id))
        XCTAssertEqual(all.selected(importable).count, 2)
        XCTAssertFalse(all.selected(importable).contains(where: { $0.id == existing.id }))
    }

    func testProviderConfigurationPreviewIsSummaryOnlyAndKeepsLegacyValidation() throws {
        let data = Data(#"{"providerType":"openAI","credentialType":"apiKey","label":"Personal","customBaseURL":"https://private.invalid","apiKey":"synthetic-secret","models":[{"modelId":"example-model","displayName":"Example"}]}"#.utf8)
        let preview = try R27ProviderTemplate.preview(data)
        XCTAssertEqual(preview.provider, .openAI)
        XCTAssertEqual(preview.modelCount, 1)
        XCTAssertEqual(try R27ProviderTemplate.validate(data), String(decoding: data, as: UTF8.self))
        XCTAssertThrowsError(try R27ProviderTemplate.preview(Data("{}".utf8)))
    }

    func testExportRequiresExplicitSelectionAndSkipsAPIKeysAndRoundTripsIssuer() throws {
        var oauth = R25Account(region: .global, uid: "fictional-export", label: "Fake Export", accessToken: "synthetic-export-token", refreshToken: "synthetic-export-refresh", expiresAt: Date(timeIntervalSince1970: 1_893_456_000), isAPIKey: false)
        oauth.transferDomain = "codebuddy.ai"
        var apiKey = R25Account(region: .global, uid: "synthetic-api-key", label: "Fake API", accessToken: "synthetic-secret-key", refreshToken: nil, expiresAt: nil, isAPIKey: true)
        apiKey.transferDomain = nil
        let encoded = try R25Transfer.encode([oauth, apiKey])
        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(text.contains("codebuddy.ai"))
        XCTAssertTrue(text.contains("1893456000000"))
        XCTAssertFalse(text.contains("synthetic-secret-key"))
        XCTAssertEqual(try R25Transfer.decode(encoded).first?.transferDomain, "codebuddy.ai")
        XCTAssertThrowsError(try R25Transfer.encode([apiKey]))
    }

    func testUnknownRegionAndOversizedFileAreRejectedWithoutEchoingInput() {
        let invalid = Data(#"[{"uid":"private","domain":"workbuddy.ai.evil.example","access_token":"synthetic"}]"#.utf8)
        XCTAssertThrowsError(try R25Transfer.decode(invalid)) { error in
            XCTAssertEqual(error as? R25Transfer.Failure, .noImportableAccounts)
            XCTAssertFalse(error.localizedDescription.contains("evil.example"))
        }
        XCTAssertThrowsError(try R25Transfer.decode(Data(repeating: 0x20, count: R25Transfer.maximumFileBytes + 1))) { error in
            XCTAssertEqual(error as? R25Transfer.Failure, .fileTooLarge)
        }
    }

    func testTestAuthorizationMatchesOnlyCurrentAccountSnapshot() {
        let old = R25Account(region: .global, uid: "test", label: "A", accessToken: "synthetic", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        var changed = old
        changed.label = "B"
        XCTAssertTrue(old.matchesAuthorization(of: changed))
        changed.accessToken = "replacement"
        XCTAssertFalse(old.matchesAuthorization(of: changed))
        changed = old
        changed.authorizationVersion = UUID()
        XCTAssertFalse(old.matchesAuthorization(of: changed))
    }

    func testVaultUpsertInsertOnlyAndLockedReadRecoveryUsingSyntheticStorage() async throws {
        let storage = R25MemoryStorage()
        let vault = R25Vault(storage: storage)
        let initial = R25Account(region: .cn, uid: "fictional-store", label: "Fake Store", accessToken: "synthetic-before", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let refreshed = R25Account(region: .cn, uid: "fictional-store", label: "Fake Store", accessToken: "synthetic-after", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let inserted = try await vault.insertNew([initial])
        let duplicates = try await vault.insertNew([refreshed])
        let original = try await vault.accounts()
        XCTAssertEqual(inserted, 1)
        XCTAssertEqual(duplicates, 0)
        XCTAssertEqual(original.first?.accessToken, "synthetic-before")
        let initialVersion = try XCTUnwrap(original.first?.authorizationVersion)
        try await vault.replaceExisting(refreshed)
        let reauthorized = try await vault.accounts()
        let version = try XCTUnwrap(reauthorized.first?.authorizationVersion)
        XCTAssertNotEqual(initialVersion, version)
        try await vault.rename(id: initial.id, label: "Local alias")
        let updated = try await vault.accounts()
        XCTAssertEqual(updated.first?.authorizationVersion, version)
        XCTAssertEqual(updated.first?.label, "Local alias")
        XCTAssertEqual(updated.first?.accessToken, "synthetic-after")
        storage.setReadable(false)
        do {
            try await vault.save([initial])
            XCTFail("An unreadable Keychain item must not look empty.")
        } catch { XCTAssertEqual(error as? R25Vault.Failure, .keychain(errSecInteractionNotAllowed)) }
        storage.setReadable(true)
        let recovered = try await vault.accounts()
        XCTAssertEqual(recovered.first?.accessToken, "synthetic-after")
        try await vault.remove(id: initial.id)
        do {
            try await vault.replaceExisting(refreshed)
            XCTFail("A stale preview must not restore a deleted account")
        } catch { XCTAssertEqual(error as? R25Vault.Failure, .invalidAccount) }
        let removed = try await vault.accounts()
        XCTAssertTrue(removed.isEmpty)
    }

    func testFailedKeychainWriteLeavesSnapshotAndAllowsRetry() async throws {
        let storage = R25MemoryStorage()
        let vault = R25Vault(storage: storage)
        let cn = R25Account(region: .cn, uid: "fictional", label: "Same", accessToken: "synthetic-cn", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        let global = R25Account(region: .global, uid: "fictional", label: "Same", accessToken: "synthetic-global", refreshToken: nil, expiresAt: nil, isAPIKey: false)
        try await vault.save([cn])
        storage.setWritable(false)
        do {
            try await vault.save([global])
            XCTFail("A failed write must be reported.")
        } catch { XCTAssertEqual(error as? R25Vault.Failure, .keychain(errSecNotAvailable)) }
        let beforeRetry = try await vault.accounts()
        XCTAssertEqual(beforeRetry.map { $0.id }, [cn.id])
        storage.setWritable(true)
        try await vault.save([global])
        let afterRetry = try await vault.accounts()
        XCTAssertEqual(afterRetry.map { $0.id }, [cn.id, global.id])
    }
}

/// Synthetic lock-backed storage; no Keychain access and no genuine credential data.
private final class R25MemoryStorage: R25VaultStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    private var readable = true
    private var writable = true

    func read() throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard readable else { throw R25Vault.Failure.keychain(errSecInteractionNotAllowed) }
        return value
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard writable else { throw R25Vault.Failure.keychain(errSecNotAvailable) }
        value = data
    }

    func setReadable(_ isReadable: Bool) {
        lock.lock(); defer { lock.unlock() }
        readable = isReadable
    }

    func setWritable(_ isWritable: Bool) {
        lock.lock(); defer { lock.unlock() }
        writable = isWritable
    }
}
