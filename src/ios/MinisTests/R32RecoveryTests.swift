import XCTest
@testable import Minis

final class R32RecoveryTests: XCTestCase {
    private let model = "synthetic-recovery-model"

    @MainActor
    func testRegionalModelRateParserKeepsLegacyCreditsAndRejectsCustomNames() {
        let legacy = R30ModelRow.parseCatalogRateTitle(name: "deepseek-chat · x0.13 credits", displayName: "deepseek-chat · x0.13 credits", regional: true)
        XCTAssertEqual(legacy?.name, "deepseek-chat")
        XCTAssertEqual(legacy?.rate, "x0.13")

        let custom = R30ModelRow.parseCatalogRateTitle(name: "Mine · x0.13 credits", displayName: "My custom model", regional: true)
        XCTAssertEqual(custom?.name, "My custom model")
        XCTAssertEqual(custom?.rate, "x0.13")
        XCTAssertNil(R30ModelRow.parseCatalogRateTitle(name: "deepseek-chat · x0.13 credits", displayName: "deepseek-chat", regional: false))
        XCTAssertNil(R30ModelRow.parseCatalogRateTitle(name: "My model · premium", displayName: "My model", regional: true))
    }

    @MainActor
    func testExplicitRecoveryChangesOnlyTheDurableBinding() async throws {
        let suite = "R32Recovery.binding." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = account(uid: "old-synthetic", label: "Old")
        let target = account(uid: "new-synthetic", label: "Target")
        let state = configured(defaults: defaults, accounts: [old, target])
        let initial = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [old.id] }
        XCTAssertEqual(initial.accountID, old.id)
        try state.commitSend(initial)

        try await state.rebindAfterAuthorizationFailure(
            target.id, expectedBoundAccountID: old.id, region: .cn, modelID: model,
            sessionID: "session", expectedAuthorization: target, stillCurrent: { true }
        ) { [old, target] }

        XCTAssertEqual(state.current(.cn, sessionID: "session"), target.id)
        let persisted = try XCTUnwrap(defaults.data(forKey: "r29.workbuddy.bindings.cn.v1"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: persisted), ["session": target.id])
        let next = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [target.id] }
        XCTAssertEqual(next.accountID, target.id)
        state.cancel(next)
    }

    @MainActor
    func testRecoveryRejectsStaleSessionOrChangedOriginalBinding() async throws {
        let suite = "R32Recovery.stale." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = configured(defaults: defaults, accounts: [])
        let old = account(uid: "old-stale", label: "Old")
        let target = account(uid: "new-stale", label: "Target")
        state.update(.cn) { $0.members = [old.id, target.id] }
        state.recordCatalog([model], accountID: old.id)
        state.recordCatalog([model], accountID: target.id)
        let reservation = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [old.id] }
        try state.commitSend(reservation)

        do {
            try await state.rebindAfterAuthorizationFailure(
                target.id, expectedBoundAccountID: old.id, region: .cn, modelID: model,
                sessionID: "session", expectedAuthorization: target, stillCurrent: { false }
            ) { [target] }
            XCTFail("A stale UI/session must not replace a binding")
        } catch { XCTAssertEqual(error as? R26Pool.Failure, .reservationExpired) }
        XCTAssertEqual(state.current(.cn, sessionID: "session"), old.id)

        do {
            try await state.rebindAfterAuthorizationFailure(
                target.id, expectedBoundAccountID: target.id, region: .cn, modelID: model,
                sessionID: "session", expectedAuthorization: target, stillCurrent: { true }
            ) { [target] }
            XCTFail("A changed original binding must fail closed")
        } catch { XCTAssertEqual(error as? R26Pool.Failure, .reservationExpired) }
        XCTAssertEqual(state.current(.cn, sessionID: "session"), old.id)
    }

    @MainActor
    func testRecoveryRequiresUnchangedAuthorizedAccountSnapshot() async throws {
        let suite = "R32Recovery.auth." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = account(uid: "old-auth", label: "Old")
        let target = account(uid: "new-auth", label: "Target")
        let state = configured(defaults: defaults, accounts: [old, target])
        let initial = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [old.id] }
        try state.commitSend(initial)
        var renewed = target
        renewed.authorizationVersion = UUID()

        do {
            try await state.rebindAfterAuthorizationFailure(
                target.id, expectedBoundAccountID: old.id, region: .cn, modelID: model,
                sessionID: "session", expectedAuthorization: target, stillCurrent: { true }
            ) { [old, renewed] }
            XCTFail("An authorization-version change must require a fresh confirmation")
        } catch { XCTAssertEqual(error as? R26Pool.Failure, .manualUnavailable) }
        XCTAssertEqual(state.current(.cn, sessionID: "session"), old.id)
    }

    @MainActor
    func testRecoveryRejectsPendingReservationAndHonorsManualPolicy() async throws {
        let suite = "R32Recovery.pending." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = account(uid: "old-policy", label: "Old")
        let target = account(uid: "new-policy", label: "Target")
        let state = configured(defaults: defaults, accounts: [old, target])
        let initial = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [old.id] }
        try state.commitSend(initial)
        state.update(.cn) { $0.policy = .manual; $0.preferred = old.id }

        do {
            try await state.rebindAfterAuthorizationFailure(
                target.id, expectedBoundAccountID: old.id, region: .cn, modelID: model,
                sessionID: "session", expectedAuthorization: target, stillCurrent: { true }
            ) { [old, target] }
            XCTFail("Manual mode cannot silently bind a non-preferred account")
        } catch { XCTAssertEqual(error as? R26Pool.Failure, .manualUnavailable) }
        XCTAssertEqual(state.current(.cn, sessionID: "session"), old.id)

        state.update(.cn) { $0.preferred = target.id }
        let pending = try await state.reserve(.cn, modelID: model, sessionID: "session", persist: true) { [old.id] }
        XCTAssertTrue(state.hasPendingReservation(region: .cn, sessionID: "session"))
        do {
            try await state.rebindAfterAuthorizationFailure(
                target.id, expectedBoundAccountID: old.id, region: .cn, modelID: model,
                sessionID: "session", expectedAuthorization: target, stillCurrent: { true }
            ) { [old, target] }
            XCTFail("A pending request reservation must prevent recovery")
        } catch { XCTAssertEqual(error as? R26Pool.Failure, .reservationExpired) }
        state.cancel(pending)
        XCTAssertFalse(state.hasPendingReservation(region: .cn, sessionID: "session"))
    }

    @MainActor
    func testSmartPolicyIgnoresManualPreferredAccount() async throws {
        let a = account(uid: "smart-a", label: "A")
        let b = account(uid: "smart-b", label: "B")
        let state = configured(defaults: nil, accounts: [a, b])
        state.update(.cn) { $0.policy = .smart; $0.preferred = b.id }
        let selected = try await state.select(.cn, modelID: model, sessionID: "smart-session") { [a.id, b.id] }
        XCTAssertEqual(selected, min(a.id, b.id))
    }

    @MainActor
    private func configured(defaults: UserDefaults?, accounts: [R25Account]) -> R26Pool.State {
        let state = R26Pool.State(defaults: defaults)
        let ids = Set(accounts.map(\.id))
        state.update(.cn) { $0.members = ids; $0.policy = .roundRobin }
        for id in ids { state.recordCatalog([model], accountID: id) }
        return state
    }

    private func account(uid: String, label: String) -> R25Account {
        var account = R25Account(region: .cn, uid: uid, label: label, accessToken: "synthetic-token",
                                 refreshToken: nil, expiresAt: Date().addingTimeInterval(3_600), isAPIKey: false)
        account.authorizationVersion = UUID()
        return account
    }
}
