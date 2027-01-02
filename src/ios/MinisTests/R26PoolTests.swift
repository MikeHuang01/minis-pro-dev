import XCTest
@testable import Minis

final class R26PoolTests: XCTestCase {
    private let a = String(repeating: "a", count: 64)
    private let b = String(repeating: "b", count: 64)
    private let c = String(repeating: "c", count: 64)
    private let model = "synthetic-model"

    @MainActor func testFreshPoolDefaultsToSmartWithoutOverwritingSavedChoices() throws {
        let suite = "R31.policy." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let state = R26Pool.State(defaults: prefs)
        XCTAssertEqual(state.settings(.cn).policy, .smart)
        XCTAssertEqual(state.settings(.global).policy, .smart)
        state.update(.cn) { $0.members = [a]; $0.policy = .roundRobin }
        state.update(.global) { $0.members = [b]; $0.policy = .manual; $0.preferred = b }
        let fresh = R26Pool.State(defaults: prefs)
        XCTAssertEqual(fresh.settings(.cn).policy, .roundRobin)
        XCTAssertEqual(fresh.settings(.global).policy, .manual)
        XCTAssertEqual(fresh.settings(.global).preferred, b)
    }

    @MainActor func testDeferredCatalogIsLocalAndScopedToOneNewProvider() throws {
        let suite = "R31.discovery." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ProviderConfigStore.discoveryDeferred("new", defaults: prefs))
        ProviderConfigStore.setDiscoveryDeferred(true, for: "new", defaults: prefs)
        XCTAssertTrue(ProviderConfigStore.discoveryDeferred("new", defaults: prefs))
        XCTAssertFalse(ProviderConfigStore.discoveryDeferred("existing", defaults: prefs))
        ProviderConfigStore.setDiscoveryDeferred(false, for: "new", defaults: prefs)
        XCTAssertFalse(ProviderConfigStore.discoveryDeferred("new", defaults: prefs))
    }

    func testRegionalIDsDoNotCaptureLegacyOrCustomProviders() {
        XCTAssertEqual(R26Pool.instanceID(.cn), "r26-workbuddy-cn")
        XCTAssertEqual(R26Pool.instanceID(.global), "r26-workbuddy-global")
        XCTAssertEqual(R26Pool.region("r26-workbuddy-cn"), .cn)
        XCTAssertEqual(R26Pool.region("r26-workbuddy-global"), .global)
        XCTAssertNil(R26Pool.region("r25-workbuddy-" + a))
        XCTAssertNil(R26Pool.region("r26-workbuddy-cn-extra"))
    }

    @MainActor
    func testRequiresExplicitMembershipAndExactCatalogInRegion() async throws {
        let state = R26Pool.State(defaults: nil)
        state.recordCatalog([model], accountID: a)
        await assertFailure(.noMembers) {
            try await state.select(.cn, modelID: model, sessionID: "cn-1") {
                XCTFail("No local inventory read before pool authorization")
                return [a]
            }
        }
        state.update(.cn) { $0.members = [a, b] }
        state.recordCatalog(["another-model"], accountID: b)
        state.recordCatalog([model], accountID: c)
        await assertFailure(.noEligibleAccount) {
            try await state.select(.cn, modelID: model, sessionID: "cn-1") { [b, c] }
        }
        XCTAssertNil(state.current(.cn, sessionID: "cn-1"))
        let selected = try await state.select(.cn, modelID: model, sessionID: "cn-1") { [a, b, c] }
        XCTAssertEqual(selected, a)
        state.update(.global) { $0.members = [c] }
        let otherRegion = try await state.select(.global, modelID: model, sessionID: "cn-1") { [c] }
        XCTAssertEqual(otherRegion, c)
        XCTAssertEqual(state.current(.cn, sessionID: "cn-1"), a)
    }

    @MainActor
    func testRoundRobinAllocatesOnlyNewConversationsAndIgnoresBalances() async throws {
        let state = configured()
        state.recordBalance(0.0 as Double, accountID: a)
        state.recordBalance(10_000.0 as Double, accountID: b)
        let first = try await state.select(.cn, modelID: model, sessionID: "s1") { [a, b] }
        XCTAssertEqual(first, a)
        let same = try await state.select(.cn, modelID: model, sessionID: "s1") {
            XCTFail("A new inventory read is not needed for an existing binding")
            return []
        }
        XCTAssertEqual(same, a)
        let second = try await state.select(.cn, modelID: model, sessionID: "s2") { [a, b] }
        XCTAssertEqual(second, b)
        let third = try await state.select(.cn, modelID: model, sessionID: "s3") { [a, b] }
        XCTAssertEqual(third, a)
    }

    @MainActor
    func testSmartIgnoresManualPreferenceAndUsesAssignmentRecency() async throws {
        let state = configured()
        state.update(.cn) {
            $0.policy = .smart
            $0.preferred = b
        }
        state.recordBalance(100.0 as Double, accountID: a)
        state.recordBalance(0.0 as Double, accountID: b)
        let first = try await state.select(.cn, modelID: model, sessionID: "s1") { [a, b] }
        XCTAssertEqual(first, a)
        XCTAssertEqual(state.settings(.cn).preferred, b)
        state.update(.cn) { $0.preferred = nil }
        let next = try await state.select(.cn, modelID: model, sessionID: "s2") { [a, b] }
        XCTAssertEqual(next, b)
        let leastRecent = try await state.select(.cn, modelID: model, sessionID: "s3") { [a, b] }
        XCTAssertEqual(leastRecent, a)
    }

    @MainActor
    func testManualFailsClosedAndPolicyChangesDoNotRebind() async throws {
        let state = configured()
        state.update(.cn) { $0.policy = .manual }
        await assertFailure(.manualUnavailable) {
            try await state.select(.cn, modelID: model, sessionID: "manual") { [a, b] }
        }
        state.update(.cn) { $0.preferred = b }
        await assertFailure(.manualUnavailable) {
            try await state.select(.cn, modelID: model, sessionID: "manual") { [a] }
        }
        let chosen = try await state.select(.cn, modelID: model, sessionID: "manual") { [a, b] }
        XCTAssertEqual(chosen, b)
        state.update(.cn) { $0.preferred = a }
        let unchanged = try await state.select(.cn, modelID: model, sessionID: "manual") { [a] }
        XCTAssertEqual(unchanged, b)
        XCTAssertFalse(state.clearRevokedBinding(.cn, sessionID: "manual"))
    }

    @MainActor
    func testUnavailableModelAndRevocationCannotSilentlySwitch() async throws {
        let state = configured()
        state.recordCatalog([model, "another-model"], accountID: a)
        let selected = try await state.select(.cn, modelID: model, sessionID: "existing") { [a, b] }
        XCTAssertEqual(selected, a)
        let sameAccount = try await state.select(.cn, modelID: "another-model", sessionID: "existing") { [a, b] }
        XCTAssertEqual(sameAccount, a)
        state.recordCatalog(["another-model"], accountID: a)
        await assertFailure(.boundModelUnavailable) {
            try await state.select(.cn, modelID: model, sessionID: "existing") { [a, b] }
        }
        XCTAssertFalse(state.clearRevokedBinding(.cn, sessionID: "existing"))
        state.update(.cn) { $0.members = [b] }
        await assertFailure(.boundAccountRevoked) {
            try await state.select(.cn, modelID: model, sessionID: "existing") { [b] }
        }
        XCTAssertEqual(state.current(.cn, sessionID: "existing"), a)
        XCTAssertTrue(state.clearRevokedBinding(.cn, sessionID: "existing"))
        let nextSend = try await state.select(.cn, modelID: model, sessionID: "existing") { [b] }
        XCTAssertEqual(nextSend, b)
    }

    @MainActor
    func testConcurrentSelectionRechecksAnEstablishedBinding() async throws {
        let state = configured()
        let selected = try await state.select(.cn, modelID: model, sessionID: "shared") {
            let firstFinished = try await state.select(.cn, modelID: model, sessionID: "shared") { [b] }
            XCTAssertEqual(firstFinished, b)
            return [a]
        }
        XCTAssertEqual(selected, b)
        XCTAssertEqual(state.current(.cn, sessionID: "shared"), b)
    }

    @MainActor
    func testMembershipChangeDuringReadIsRespected() async throws {
        let state = configured()
        await assertFailure(.noMembers) {
            try await state.select(.cn, modelID: model, sessionID: "revoked-during-read") {
                state.update(.cn) { $0.members = [] }
                return [a, b]
            }
        }
        XCTAssertNil(state.current(.cn, sessionID: "revoked-during-read"))
    }

    @MainActor
    func testMissingSessionAndCapacityNeverEvictOrReassign() async throws {
        let state = configured(bindingLimit: 1)
        await assertFailure(.missingSession) {
            try await state.select(.cn, modelID: model, sessionID: nil) { [a, b] }
        }
        let first = try await state.select(.cn, modelID: model, sessionID: "s1") { [a, b] }
        XCTAssertEqual(first, a)
        await assertFailure(.capacityReached) {
            try await state.select(.cn, modelID: model, sessionID: "s2") { [a, b] }
        }
        XCTAssertEqual(state.current(.cn, sessionID: "s1"), a)
    }

    @MainActor
    func testPersistsSeparateRegionSettingsAndCatalogButNeverSessionOrBalance() async throws {
        let suite = "R26PoolTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstState = R26Pool.State(defaults: defaults)
        firstState.update(.cn) {
            $0.members = [a]
            $0.policy = .manual
            $0.preferred = a
        }
        firstState.update(.global) { $0.members = [b] }
        firstState.recordBalance(42.0 as Double, accountID: a)
        firstState.recordCatalog([model], accountID: a)
        let selected = try await firstState.select(.cn, modelID: model, sessionID: "synthetic-private-session") { [a] }
        XCTAssertEqual(selected, a)
        let persisted = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertEqual(persisted.keys.sorted(), ["r26.workbuddy.catalog.v1", "r26.workbuddy.pool.cn.v1", "r26.workbuddy.pool.global.v1"])
        let data = try XCTUnwrap(persisted["r26.workbuddy.pool.cn.v1"] as? Data)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(fields.keys.sorted(), ["members", "policy", "preferred"])
        let cached = try XCTUnwrap(persisted["r26.workbuddy.catalog.v1"] as? Data)
        XCTAssertEqual(try JSONDecoder().decode([String: Set<String>].self, from: cached), [a: [model]])
        let freshState = R26Pool.State(defaults: defaults)
        XCTAssertEqual(freshState.settings(.cn), firstState.settings(.cn))
        XCTAssertEqual(freshState.settings(.global).members, [b])
        XCTAssertNil(freshState.current(.cn, sessionID: "synthetic-private-session"))
        XCTAssertNil(freshState.balance(a))
        let restored = try await freshState.select(.cn, modelID: model, sessionID: "fresh") { [a] }
        XCTAssertEqual(restored, a)
        freshState.invalidateAccountMetadata(a)
        let afterInvalidation = R26Pool.State(defaults: defaults)
        await assertFailure(.manualUnavailable) {
            try await afterInvalidation.select(.cn, modelID: model, sessionID: "not-cached") { [a] }
        }
    }

    @MainActor
    func testManualModelStaysSeparateFromConfirmedCatalog() async throws {
        let suite = "R26PoolTests.manual." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = R26Pool.State(defaults: defaults)
        state.update(.cn) { $0.members = [a] }
        state.recordCatalog([model], accountID: a)
        XCTAssertTrue(state.addManualModel("explicit-model", accountID: a))
        XCTAssertTrue(state.addManualModel("explicit-model", accountID: a))
        XCTAssertFalse(state.addManualModel("https://example.invalid/private", accountID: a))
        state.recordCatalog(["new-confirmed-model"], accountID: a)
        let fresh = R26Pool.State(defaults: defaults)
        let confirmed = try XCTUnwrap(defaults.data(forKey: "r26.workbuddy.catalog.v1"))
        XCTAssertEqual(try JSONDecoder().decode([String: Set<String>].self, from: confirmed), [a: ["new-confirmed-model"]])
        XCTAssertTrue(fresh.supports("explicit-model", accountID: a))
        XCTAssertFalse(fresh.supports("explicit-model", accountID: b))
        let actual = try await fresh.select(.cn, modelID: "explicit-model", sessionID: "manual-model") { [a] }
        XCTAssertEqual(actual, a)
        XCTAssertTrue(fresh.addManualModel("explicit-model", accountID: b))
        await assertFailure(.noEligibleAccount) {
            try await fresh.select(.cn, modelID: "explicit-model", sessionID: "not-authorized") { [b] }
        }
        fresh.invalidateAccountMetadata(a)
        await assertFailure(.boundModelUnavailable) {
            try await fresh.select(.cn, modelID: "explicit-model", sessionID: "manual-model") { [a] }
        }
    }

    @MainActor
    func testExplicitManualPinCannotReplaceAuthorizedBinding() async throws {
        let state = configured(bindingLimit: 1)
        try await state.bindManually(b, region: .cn, modelID: model, sessionID: "chosen") { [a, b] }
        let selected = try await state.select(.cn, modelID: model, sessionID: "chosen") { [a, b] }
        XCTAssertEqual(selected, b)
        await assertFailure(.bindingImmutable) {
            try await state.bindManually(a, region: .cn, modelID: model, sessionID: "chosen") { [a, b] }
            return a
        }
        state.update(.cn) { $0.members = [a] }
        try await state.bindManually(a, region: .cn, modelID: model, sessionID: "chosen") { [a] }
        XCTAssertEqual(state.current(.cn, sessionID: "chosen"), a)
    }

    @MainActor
    func testLocalEligibilityRejectsExpiredOrWrongIssuerWithoutProbing() {
        let now = Date(timeIntervalSince1970: 100)
        let apiKey = R25Account(region: .global, uid: "synthetic", label: "Synthetic",
                                accessToken: "synthetic-token", refreshToken: nil, expiresAt: nil, isAPIKey: true)
        XCTAssertTrue(R26Pool.isLocallyUsable(apiKey, region: .global, now: now))
        XCTAssertFalse(R26Pool.isLocallyUsable(apiKey, region: .cn, now: now))
        var oauth = R25Account(region: .global, uid: "synthetic", label: "Synthetic",
                               accessToken: "synthetic-token", refreshToken: nil,
                               expiresAt: Date(timeIntervalSince1970: 101), isAPIKey: false)
        oauth.transferDomain = "www.workbuddy.ai"
        XCTAssertTrue(R26Pool.isLocallyUsable(oauth, region: .global, now: now))
        oauth.transferDomain = "www.codebuddy.ai"
        XCTAssertFalse(R26Pool.isLocallyUsable(oauth, region: .global, now: now))
        oauth.transferDomain = "www.workbuddy.ai.example"
        XCTAssertFalse(R26Pool.isLocallyUsable(oauth, region: .global, now: now))
        oauth.transferDomain = "www.workbuddy.ai"
        oauth.expiresAt = now
        XCTAssertFalse(R26Pool.isLocallyUsable(oauth, region: .global, now: now))
    }

    @MainActor
    func testCancelledOrRejectedReservationDoesNotAdvanceRoundRobin() async throws {
        let state = configured()
        let discarded = try await state.reserve(.cn, modelID: model, sessionID: "discarded") { [a, b] }
        XCTAssertEqual(discarded.accountID, a)
        XCTAssertNil(state.current(.cn, sessionID: "discarded"))
        state.cancel(discarded)
        XCTAssertThrowsError(try state.commitSend(discarded)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }

        let rejected = try await state.reserve(.cn, modelID: model, sessionID: "rejected") { [a, b] }
        XCTAssertEqual(rejected.accountID, a)
        state.update(.cn) { $0.members = [b] }
        XCTAssertThrowsError(try state.commitSend(rejected)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .boundAccountRevoked)
        }
        state.update(.cn) { $0.members = [a, b] }
        let first = try await state.reserve(.cn, modelID: model, sessionID: "sent") { [a, b] }
        XCTAssertEqual(first.accountID, a)
        try state.commitSend(first)
        XCTAssertEqual(state.current(.cn, sessionID: "sent"), a)
        let repeated = try await state.reserve(.cn, modelID: model, sessionID: "sent") { [a, b] }
        try state.commitSend(repeated)
        let next = try await state.reserve(.cn, modelID: model, sessionID: "next") { [a, b] }
        XCTAssertEqual(next.accountID, b)
        state.cancel(next)
    }


    @MainActor
    func testReplacementReservationRequiresRecoveryAuthorizationAndCommit() async throws {
        let state = configured()
        state.update(.cn) { $0.recoverAuthorization = true }
        let original = try await state.reserve(.cn, modelID: model, sessionID: "replace", persist: true) { [a, b] }
        try state.commitSend(original)
        XCTAssertEqual(state.current(.cn, sessionID: "replace"), a)
        let valid: @MainActor @Sendable () -> Bool = { true }
        let decision = try state.replacement(.cn, model: model, session: "replace", prior: a, candidates: [b], revision: UUID(), valid: valid)
        guard case .replace(let replacement) = decision else { return XCTFail("Expected replacement") }
        let pending = try await R33PoolDispatch.$replacement.withValue(replacement) {
            try await state.reserve(.cn, modelID: model, sessionID: "replace", persist: true) { [a, b] }
        }
        XCTAssertEqual(pending.accountID, b)
        XCTAssertEqual(state.current(.cn, sessionID: "replace"), a)
        state.cancel(pending)
        XCTAssertEqual(state.current(.cn, sessionID: "replace"), a)
        let decision2 = try state.replacement(.cn, model: model, session: "replace", prior: a, candidates: [b], revision: UUID(), valid: valid)
        guard case .replace(let replacement2) = decision2 else { return XCTFail("Expected replacement") }
        let committed = try await R33PoolDispatch.$replacement.withValue(replacement2) {
            try await state.reserve(.cn, modelID: model, sessionID: "replace", persist: true) { [a, b] }
        }
        try state.commitSend(committed)
        XCTAssertEqual(state.current(.cn, sessionID: "replace"), b)
    }

    @MainActor
    func testRecoverySwitchOffManualAndExhaustionAreFailClosed() async throws {
        let state = configured()
        state.update(.cn) { $0.recoverAuthorization = true }
        let original = try await state.reserve(.cn, modelID: model, sessionID: "guard", persist: true) { [a, b] }
        try state.commitSend(original)
        let valid: @MainActor @Sendable () -> Bool = { true }
        let decision = try state.replacement(.cn, model: model, session: "guard", prior: a, candidates: [b], revision: UUID(), valid: valid)
        guard case .replace(let proposed) = decision else { return XCTFail("Expected replacement") }
        let pending = try await R33PoolDispatch.$replacement.withValue(proposed) {
            try await state.reserve(.cn, modelID: model, sessionID: "guard", persist: true) { [a, b] }
        }
        state.update(.cn) { $0.recoverAuthorization = false }
        XCTAssertFalse(state.settings(.cn).canRecover)
        XCTAssertThrowsError(try state.commitSend(pending)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
        XCTAssertEqual(state.current(.cn, sessionID: "guard"), a)
        XCTAssertThrowsError(try state.replacement(.cn, model: model, session: "guard", prior: a, candidates: [b], revision: UUID(), valid: valid)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
        state.update(.cn) { $0.recoverAuthorization = true; $0.policy = .manual; $0.preferred = a }
        XCTAssertFalse(state.settings(.cn).canRecover)
        XCTAssertThrowsError(try state.replacement(.cn, model: model, session: "guard", prior: a, candidates: [b], revision: UUID(), valid: valid)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
        state.update(.cn) { $0.policy = .roundRobin; $0.recoverAuthorization = true }
        let exhausted = try state.replacement(.cn, model: model, session: "guard", prior: a, candidates: [a], revision: UUID(), valid: valid)
        guard case .exhausted = exhausted else { return XCTFail("Expected exhausted pool") }
        XCTAssertEqual(state.current(.cn, sessionID: "guard"), a)
    }

    @MainActor
    func testSameSessionIDKeepsRegionalBindingsAndRecoveryAuthorizationSeparate() async throws {
        let state = configured()
        state.update(.global) { $0.members = [c]; $0.policy = .roundRobin }
        state.recordCatalog([model], accountID: c)
        let cn = try await state.reserve(.cn, modelID: model, sessionID: "regional", persist: true) { [a, b] }
        try state.commitSend(cn)
        let global = try await state.reserve(.global, modelID: model, sessionID: "regional", persist: true) { [c] }
        try state.commitSend(global)
        XCTAssertEqual(state.current(.cn, sessionID: "regional"), a)
        XCTAssertEqual(state.current(.global, sessionID: "regional"), c)
        state.update(.cn) { $0.recoverAuthorization = true }
        XCTAssertTrue(state.settings(.cn).canRecover)
        XCTAssertFalse(state.settings(.global).canRecover)
        XCTAssertThrowsError(try state.replacement(.global, model: model, session: "regional", prior: c, candidates: [], revision: UUID(), valid: { true })) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
    }

    @MainActor
    func testManualReservationNeedsExactPreferredMember() async throws {
        let state = configured()
        state.update(.cn) { $0.policy = .manual; $0.preferred = b }
        let selected = try await state.reserve(.cn, modelID: model, sessionID: "manual-reserve") { [a, b] }
        XCTAssertEqual(selected.accountID, b)
        state.update(.cn) { $0.preferred = a }
        XCTAssertThrowsError(try state.commitSend(selected)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
        XCTAssertNil(state.current(.cn, sessionID: "manual-reserve"))
    }

    @MainActor
    func testPoolPreflightUsesTheExactModelAndExistingAccount() async throws {
        let state = configured()
        let backup = "same-region-backup"
        state.recordCatalog([model, backup], accountID: b)
        XCTAssertNil(state.eligibilityFailure(.cn, modelID: backup, sessionID: "unbound", localIDs: [b]))
        XCTAssertEqual(state.eligibilityFailure(.cn, modelID: backup, sessionID: "unbound", localIDs: [a]), .noEligibleAccount)
        XCTAssertNil(state.current(.cn, sessionID: "unbound"))
        let first = try await state.reserve(.cn, modelID: model, sessionID: "bound") { [a, b] }
        XCTAssertEqual(first.accountID, a)
        try state.commitSend(first)
        XCTAssertEqual(state.eligibilityFailure(.cn, modelID: backup, sessionID: "bound", localIDs: [a, b]), .boundModelUnavailable)
        XCTAssertNil(state.eligibilityFailure(.cn, modelID: model, sessionID: "bound", localIDs: [a, b]))
        XCTAssertEqual(state.eligibilityFailure(.cn, modelID: model, sessionID: "bound", localIDs: [b]), .boundAccountRevoked)
        await assertFailure(.boundModelUnavailable) {
            try await state.reserve(.cn, modelID: backup, sessionID: "bound") { [a, b] }.accountID
        }
    }

    @MainActor
    func testOnlyCommittedOrdinaryBindingsSurviveRestartAndDeletionClearsThem() async throws {
        let suite = "R26PoolTests.reservations." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = R26Pool.State(defaults: defaults)
        for region in R25Region.allCases { state.update(region) { $0.members = [a, b] } }
        state.recordCatalog([model], accountID: a)
        state.recordCatalog([model], accountID: b)
        let privateSend = try await state.reserve(.cn, modelID: model, sessionID: "private-synthetic") { [a, b] }
        try state.commitSend(privateSend)
        let ordinary = try await state.reserve(.cn, modelID: model, sessionID: "ordinary-synthetic", persist: true) { [a, b] }
        XCTAssertEqual(ordinary.accountID, b)
        try state.commitSend(ordinary)
        let abandoned = try await state.reserve(.cn, modelID: model, sessionID: "unsent-synthetic", persist: true) { [a, b] }
        state.cancel(abandoned)
        let persisted = try XCTUnwrap(defaults.data(forKey: "r29.workbuddy.bindings.cn.v1"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: persisted), ["ordinary-synthetic": b])

        let restarted = R26Pool.State(defaults: defaults)
        XCTAssertNil(restarted.current(.cn, sessionID: "private-synthetic"))
        XCTAssertNil(restarted.current(.cn, sessionID: "unsent-synthetic"))
        XCTAssertNil(restarted.current(.global, sessionID: "ordinary-synthetic"))
        let restored = try await restarted.reserve(.cn, modelID: model, sessionID: "ordinary-synthetic", persist: true) { [a, b] }
        XCTAssertEqual(restored.accountID, b)
        try restarted.commitSend(restored)
        restarted.update(.cn) { $0.members = [a] }
        let revoked = R26Pool.State(defaults: defaults)
        XCTAssertEqual(revoked.current(.cn, sessionID: "ordinary-synthetic"), b)
        await assertFailure(.boundAccountRevoked) {
            try await revoked.reserve(.cn, modelID: model, sessionID: "ordinary-synthetic", persist: true) { [a] }.accountID
        }
        XCTAssertTrue(revoked.clearRevokedBinding(.cn, sessionID: "ordinary-synthetic"))
        let next = try await revoked.reserve(.global, modelID: model, sessionID: "ordinary-synthetic", persist: true) { [a, b] }
        try revoked.commitSend(next)
        revoked.removeSessionBindings(sessionID: "ordinary-synthetic")
        let clean = R26Pool.State(defaults: defaults)
        XCTAssertNil(clean.current(.cn, sessionID: "ordinary-synthetic"))
        XCTAssertNil(clean.current(.global, sessionID: "ordinary-synthetic"))
    }

    @MainActor
    func testDeletingSessionInvalidatesOutstandingReservation() async throws {
        let state = configured()
        let pending = try await state.reserve(.cn, modelID: model, sessionID: "removed", persist: true) { [a, b] }
        state.removeSessionBindings(sessionID: "removed")
        XCTAssertThrowsError(try state.commitSend(pending)) {
            XCTAssertEqual($0 as? R26Pool.Failure, .reservationExpired)
        }
        XCTAssertNil(state.current(.cn, sessionID: "removed"))
    }

    @MainActor
    private func configured(bindingLimit: Int = 16) -> R26Pool.State {
        let state = R26Pool.State(defaults: nil, bindingLimit: bindingLimit)
        state.update(.cn) { $0.members = [a, b]; $0.policy = .roundRobin }
        state.recordCatalog([model], accountID: a)
        state.recordCatalog([model], accountID: b)
        return state
    }

    @MainActor
    private func assertFailure(_ failure: R26Pool.Failure, file: StaticString = #filePath, line: UInt = #line,
                               operation: @MainActor () async throws -> String) async {
        do {
            _ = try await operation()
            XCTFail("Expected pool failure", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? R26Pool.Failure, failure, file: file, line: line)
        }
    }
}
