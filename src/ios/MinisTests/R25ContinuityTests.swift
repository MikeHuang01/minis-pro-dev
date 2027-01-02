import Foundation
import XCTest
@testable import Minis

final class R25ContinuityTests: XCTestCase {
    private typealias Policy = R25ContinuityPolicy

    func testScopesUseMostSpecificOverrideAndPreserveExplicitOff() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func resolve() -> Policy.Budget? {
            Policy.resolve(sessionID: "chat", entryID: "service/model", providerID: "service", defaults: defaults)
        }
        func source() -> Policy.Scope? {
            Policy.effective(sessionID: "chat", entryID: "service/model", providerID: "service", defaults: defaults)?.scope
        }
        XCTAssertNil(resolve())
        XCTAssertNil(source())
        Policy.write(.init(tokenLimit: 320_000), scope: .global, defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 320_000)
        XCTAssertEqual(source(), .global)
        Policy.write(.init(userRoundLimit: 100), scope: .provider(instanceID: "service"), defaults: defaults)
        XCTAssertEqual(resolve()?.userRoundLimit, 100)
        XCTAssertNil(resolve()?.tokenLimit)
        XCTAssertEqual(source(), .provider(instanceID: "service"))
        Policy.write(.init(tokenLimit: 200_000, preference: .quality), scope: .model(entryID: "service/model"), defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 200_000)
        XCTAssertEqual(resolve()?.preference, .quality)
        XCTAssertEqual(source(), .model(entryID: "service/model"))
        Policy.write(.init(), scope: .session(sessionID: "chat"), defaults: defaults)
        XCTAssertEqual(resolve(), .init())
        XCTAssertEqual(source(), .session(sessionID: "chat"))
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: 900_000, realUserRoundsAfterMarker: 300, budget: resolve()))
        Policy.write(nil, scope: .session(sessionID: "chat"), defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 200_000)
        XCTAssertEqual(Policy.resolve(sessionID: nil, entryID: "other/model", providerID: "other", defaults: defaults)?.tokenLimit, 320_000)
    }

    func testDraftPreviewMatchesSaveWithoutChangingStoredRules() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let global = Policy.Budget(userRoundLimit: 20)
        let provider = Policy.Scope.provider(instanceID: "service")
        let model = Policy.Scope.model(entryID: "service/model")
        let modelBudget = Policy.Budget(tokenLimit: 32_000)
        Policy.write(global, scope: .global, defaults: defaults)
        Policy.write(modelBudget, scope: model, defaults: defaults)
        func preview(_ scope: Policy.Scope, _ budget: Policy.Budget?) -> Policy.Resolution? {
            Policy.effective(sessionID: "chat", entryID: "service/model", providerID: "service",
                             replacing: (scope: scope, budget: budget), defaults: defaults)
        }
        XCTAssertEqual(preview(model, nil), .init(scope: .global, budget: global))
        XCTAssertEqual(preview(model, .init()), .init(scope: model, budget: .init()))
        XCTAssertEqual(preview(provider, .init()), .init(scope: model, budget: modelBudget))
        let session = Policy.Scope.session(sessionID: "chat")
        let draft = Policy.Budget(estimatedModelRequestLimit: 12)
        let pending = preview(session, draft)
        XCTAssertEqual(pending, .init(scope: session, budget: draft))
        XCTAssertNil(Policy.read(session, defaults: defaults))
        XCTAssertNil(Policy.read(provider, defaults: defaults))
        XCTAssertEqual(Policy.read(model, defaults: defaults), modelBudget)
        Policy.write(draft, scope: session, defaults: defaults)
        XCTAssertEqual(Policy.effective(sessionID: "chat", entryID: "service/model", providerID: "service", defaults: defaults), pending)
        XCTAssertNil(Policy.effective(replacing: (scope: .global, budget: nil), defaults: defaults))
        XCTAssertEqual(Policy.read(.global, defaults: defaults), global)
    }

    func testOnlyExplicitModelRulesAppearAndRemovalRestoresOriginalPolicy() throws {
        let suite = UUID().uuidString
        let local = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { local.removePersistentDomain(forName: suite) }
        let id = "example/vendor/model.v1"
        let scope = R25ContinuityPolicy.Scope.model(entryID: id)
        XCTAssertTrue(R25ContinuityPolicy.configuredModels(defaults: local).isEmpty)
        R25ContinuityPolicy.write(.init(userRoundLimit: 50), scope: scope, defaults: local)
        XCTAssertEqual(R25ContinuityPolicy.configuredModels(defaults: local), Set([id]))
        R25ContinuityPolicy.write(nil, scope: scope, defaults: local)
        XCTAssertTrue(R25ContinuityPolicy.configuredModels(defaults: local).isEmpty)
        XCTAssertNil(R25ContinuityPolicy.effective(entryID: id, defaults: local))
    }

    func testCustomDraftStartsBlankAndStoresOnlyEnteredConditions() {
        var draft = Policy.CustomDraft()
        XCTAssertTrue(draft.count.isEmpty)
        XCTAssertTrue(draft.tokens.isEmpty)
        XCTAssertNil(draft.budget)
        XCTAssertNil(Policy.CustomDraft(budget: .init()).budget)
        draft.tokens = "32000"
        XCTAssertEqual(draft.budget, .init(tokenLimit: 32_000))
        XCTAssertTrue(Policy.CustomDraft(budget: draft.budget).count.isEmpty)
        draft.count = "2"
        draft.countBasis = .estimatedModelRequests
        draft.preference = .quality
        XCTAssertEqual(draft.budget, .init(tokenLimit: 32_000, estimatedModelRequestLimit: 2, preference: .quality))
        draft.tokens = ""
        draft.countBasis = .userRounds
        XCTAssertEqual(draft.budget?.userRoundLimit, 2)
        XCTAssertNil(draft.budget?.tokenLimit)
        let saved = Policy.CustomDraft(budget: .init(userRoundLimit: 100))
        XCTAssertEqual(saved.count, "100") // A previously saved limit is not changed by the new blank default.
    }

    func testDraftRejectsOutOfRangeOrMalformedFieldsEvenWithAnotherValidLimit() {
        var draft = Policy.CustomDraft()
        draft.count = " 2 "
        for tokens in ["1024", "100000000"] {
            draft.tokens = tokens
            XCTAssertNotNil(draft.budget)
        }
        for tokens in ["1023", "100000001", "abc", "9999999999999999999999"] {
            draft.tokens = tokens
            XCTAssertNil(draft.budget)
        }
        draft.tokens = "1024"
        draft.count = "100000"
        XCTAssertEqual(draft.budget?.countLimit, 100_000)
        for count in ["1", "100001", "2.5"] {
            draft.count = count
            XCTAssertNil(draft.budget)
        }
    }

    func testResetClearsAllCleanupRulesAndDetectionWithoutTouchingOtherData() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let provider = Policy.Scope.provider(instanceID: "former.provider")
        let model = Policy.Scope.model(entryID: "former.provider/model.v2")
        let session = Policy.Scope.session(sessionID: "old.session")
        Policy.write(.init(userRoundLimit: 20), scope: .global, defaults: defaults)
        Policy.write(.init(), scope: provider, defaults: defaults)
        Policy.write(.init(tokenLimit: 32_000, estimatedModelRequestLimit: 8, preference: .quality), scope: model, defaults: defaults)
        Policy.write(.init(userRoundLimit: 7), scope: session, defaults: defaults)
        defaults.set(35, forKey: "r25.continuity.session.legacy.rounds")
        defaults.set(R25LimitHint.Detection.automatic.rawValue, forKey: R25LimitHint.detectionKey)
        let unchanged = ["test.chatHistory", "r25.continuity.session.old.session.unrelated"]
        for key in unchanged { defaults.set("keep", forKey: key) }
        defaults.set(AutoCompactSetting.Mode.standard.rawValue, forKey: AutoCompactSetting.modeKey)
        defaults.set(64_000, forKey: AutoCompactSetting.tokenKey)

        Policy.resetSettings(defaults: defaults)
        Policy.resetSettings(defaults: defaults) // Idempotent.

        for scope in [Policy.Scope.global, provider, model, session, .session(sessionID: "legacy")] {
            XCTAssertNil(Policy.read(scope, defaults: defaults))
        }
        XCTAssertNil(defaults.object(forKey: R25LimitHint.detectionKey))
        let resolution = Policy.effective(sessionID: "old.session", entryID: "former.provider/model.v2",
                                          providerID: "former.provider", defaults: defaults)
        XCTAssertNil(resolution)
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: 1_000_000, realUserRoundsAfterMarker: 500, budget: resolution?.budget))
        for key in unchanged { XCTAssertEqual(defaults.string(forKey: key), "keep") }
        XCTAssertEqual(defaults.string(forKey: AutoCompactSetting.modeKey), AutoCompactSetting.Mode.standard.rawValue)
        XCTAssertEqual(defaults.integer(forKey: AutoCompactSetting.tokenKey), 64_000)
    }

    func testLegacyKeysReadUnchangedAndNewCountChoicesClearObsoleteKeys() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = Policy.Scope.model(entryID: "service/model")
        let prefix = "r25.continuity.model.service/model."
        defaults.set(320_000, forKey: prefix + "tokens")
        defaults.set(18, forKey: prefix + "rounds")
        defaults.set("quality", forKey: prefix + "preference")
        XCTAssertEqual(Policy.read(scope, defaults: defaults), .init(tokenLimit: 320_000, userRoundLimit: 18, preference: .quality))
        XCTAssertEqual(Policy.read(scope, defaults: defaults)?.countBasis, .userRounds)
        XCTAssertNil(defaults.object(forKey: prefix + "estimatedRequests"))

        Policy.write(.init(estimatedModelRequestLimit: 22), scope: scope, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: prefix + "rounds"))
        XCTAssertNil(defaults.object(forKey: prefix + "tokens"))
        XCTAssertEqual(Policy.read(scope, defaults: defaults)?.countBasis, .estimatedModelRequests)
        XCTAssertEqual(Policy.read(scope, defaults: defaults)?.countLimit, 22)

        Policy.write(.init(userRoundLimit: 19), scope: scope, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: prefix + "estimatedRequests"))
        Policy.write(.init(), scope: scope, defaults: defaults)
        XCTAssertEqual(Policy.read(scope, defaults: defaults)?.isOff, true)
        Policy.write(nil, scope: scope, defaults: defaults)
        XCTAssertNil(Policy.read(scope, defaults: defaults))
        XCTAssertNil(Policy.Budget(estimatedModelRequestLimit: 1).countLimit)
        XCTAssertNil(Policy.Budget(estimatedModelRequestLimit: 100_001).countLimit)
    }

    func testThresholdsUseSeparateTokenPreferenceAndNextUserTurn() {
        let cases: [(Policy.Preference, Int)] = [(.cost, 224_000), (.balanced, 272_000), (.quality, 304_000)]
        for (preference, threshold) in cases {
            let budget = Policy.Budget(tokenLimit: 320_000, userRoundLimit: 100, preference: preference)
            XCTAssertFalse(Policy.shouldCompact(measuredTokens: threshold - 1, realUserRoundsAfterMarker: 89, budget: budget))
            XCTAssertTrue(Policy.shouldCompact(measuredTokens: threshold, realUserRoundsAfterMarker: 89, budget: budget))
            XCTAssertTrue(Policy.shouldCompact(measuredTokens: 0, realUserRoundsAfterMarker: 99, budget: budget))
        }
        XCTAssertEqual(Policy.Budget(tokenLimit: 100_000_000, userRoundLimit: 100_000).userRoundLimit, 100_000)
        XCTAssertNil(Policy.Budget(tokenLimit: 1_023, userRoundLimit: 1).tokenLimit)
        XCTAssertNil(Policy.Budget(tokenLimit: 1_023, userRoundLimit: 1).userRoundLimit)
    }

    func testExplicitUserRoundLimitCompactsAtNinetyPercentWithSafeCeiling() {
        XCTAssertEqual(Policy.userRoundTrigger(2), 1)
        XCTAssertEqual(Policy.userRoundTrigger(10), 9)
        XCTAssertEqual(Policy.userRoundTrigger(50), 45)
        XCTAssertEqual(Policy.userRoundTrigger(100), 90)
        XCTAssertNil(Policy.userRoundTrigger(1))

        let budget = Policy.Budget(userRoundLimit: 50)
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: 0, realUserRoundsAfterMarker: 44, budget: budget))
        XCTAssertTrue(Policy.shouldCompact(measuredTokens: 0, realUserRoundsAfterMarker: 45, budget: budget))
        // Old estimated-request rules and token-only rules keep their own semantics.
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: 0, realUserRoundsAfterMarker: 999,
            estimatedModelRequestsAfterMarker: 4, budget: .init(estimatedModelRequestLimit: 5)))
        XCTAssertTrue(Policy.shouldCompact(measuredTokens: 5_440, realUserRoundsAfterMarker: 0,
            budget: .init(tokenLimit: 6_400)))
    }

    func testWritingUserRoundLimitPreservesOtherModelFields() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = Policy.Scope.model(entryID: "service/model")
        Policy.write(.init(tokenLimit: 32_000, preference: .quality), scope: scope, defaults: defaults)

        Policy.writeUserRoundLimit(50, scope: scope, defaults: defaults)
        XCTAssertEqual(Policy.read(scope, defaults: defaults), .init(tokenLimit: 32_000, userRoundLimit: 50, preference: .quality))
        Policy.writeUserRoundLimit(nil, scope: scope, defaults: defaults)
        XCTAssertEqual(Policy.read(scope, defaults: defaults), .init(tokenLimit: 32_000, preference: .quality))
    }

    func testRequestsCountRecordedResponsesWithoutPredictingTheNextRequest() {
        let budget = Policy.Budget(estimatedModelRequestLimit: 5)
        func unused() -> Int { XCTFail("Inactive threshold must not measure history"); return 999 }
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: unused(), realUserRoundsAfterMarker: unused(),
            estimatedModelRequestsAfterMarker: 4, budget: budget))
        XCTAssertTrue(Policy.shouldCompact(measuredTokens: unused(), realUserRoundsAfterMarker: unused(),
            estimatedModelRequestsAfterMarker: 5, budget: budget))
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: unused(), realUserRoundsAfterMarker: unused(),
            estimatedModelRequestsAfterMarker: unused(), budget: .init()))
    }

    func testOrdinaryChatGateRejectsPrivateHelperShortcutAndReadOnly() {
        func eligible(_ privateStorage: Bool = false, _ helper: Bool = false, _ shortcut: Bool = false, _ readOnly: Bool = false) -> Bool {
            Policy.allowsEarlyCompaction(isPrivate: privateStorage, isHelper: helper, isShortcut: shortcut, isReadOnly: readOnly)
        }
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(true))
        XCTAssertFalse(eligible(false, true))
        XCTAssertFalse(eligible(false, false, true))
        XCTAssertFalse(eligible(false, false, false, true))
    }

    @MainActor
    func testRoundsUseRawHistoryAfterMarkerAndExcludeSyntheticRows() {
        func message(_ id: String, _ parts: [AgentContentPart], role: AgentMessage.Role = .user) -> AgentMessage {
            var result = AgentMessage(role: role, parts: parts)
            result.dbMessageId = id
            return result
        }
        let history = [
            message("u1", [.text("First user turn")]),
            message("a1", [.text("Reply")], role: .assistant),
            message("tool-call", [.toolUse(id: "call", name: "test", input: [:]),
                                 .toolUse(id: "second", name: "test", input: [:])], role: .assistant),
            message("tool", [.toolResult(id: "call", name: "test", content: "done", isError: false)]),
            message("note", [.text("<system-reminder> background notice </system-reminder>")]),
            message("callback", [.text("<agent_callback kind=scheduled> background callback</agent_callback>")]),
            message("legacy-bridge", [.text(RawMessage.internalBridgeText)], role: .assistant),
            message("u2", [.text("Second user turn")]),
            message("empty", [], role: .assistant),
        ]
        func marker(last: String?, first: String? = nil, version: Int = 2) -> CompactMarker {
            .init(id: "marker", sessionId: "chat", summary: "Summary", firstKeptSortOrder: 0,
                  compactedCount: 1, createdAt: Date(timeIntervalSince1970: 0), uiBoundarySortOrder: nil,
                  boundaryMessageId: nil, firstKeptMessageId: first, lastCompactedMessageId: last, version: version)
        }
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: nil), 2)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "u1")), 1)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "u2")), 0)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: nil, first: "u2", version: 1)), 1)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "missing")), 0)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: nil, limit: 1), 1)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history + [
            message("photo", [.imageData(data: Data([1]), mimeType: "image/jpeg")])], marker: nil), 3)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: nil), 2)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: marker(last: "a1")), 1)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: marker(last: nil, first: "tool-call", version: 1)), 1)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: marker(last: "empty")), 0)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: marker(last: "missing")), 0)
        XCTAssertEqual(Policy.estimatedModelRequestsAfterMarker(history, marker: nil, limit: 1), 1)
    }

    @MainActor func testModelRoundsHandoffInsideOneToolTaskAcrossEpochs() throws {
        let goal = AgentMessage(role: .user, parts: [.text("build once")], dbMessageId: "goal")
        var source = [goal]
        for index in 1...180 {
            let id = String(index)
            source.append(AgentMessage(role: .assistant, parts: [.toolUse(id: id, name: "write", input: ["n": index])], dbMessageId: "c" + id))
            XCTAssertNil(R29continuity41Dispatch.requestSegment(in: source, freshUser: goal.anchorId, limit: 100))
            source.append(AgentMessage(role: .user, parts: [.toolResult(id: id, name: "write", content: "saved-" + id, isError: false)], dbMessageId: "r" + id))
            if index == 89 { XCTAssertNil(R29continuity41Dispatch.requestSegment(in: source, freshUser: goal.anchorId, limit: 100)) }
            if index == 90 || index == 180 {
                let next = try XCTUnwrap(R29continuity41Dispatch.requestSegment(in: source, freshUser: goal.anchorId, limit: 100))
                XCTAssertEqual(next.first?.anchorId, goal.anchorId)
                XCTAssertEqual(next.last?.anchorId, source.last?.anchorId)
                XCTAssertLessThan(next.count, 60)
                guard case .text(let record) = next[0].parts[0] else { return XCTFail("Missing ledger") }
                XCTAssertTrue(record.contains("saved-1"))
                XCTAssertEqual(source[0].parts.count, 1)
                XCTAssertNil(R29continuity41Dispatch.requestSegment(in: source, freshUser: goal.anchorId, limit: 250))
            }
        }
    }

    @MainActor func testParallelToolBatchStaysClosedAndUnsavedWorkDoesNotMove() throws {
        let goal = AgentMessage(role: .user, parts: [.text("test")], dbMessageId: "goal")
        let tools = AgentMessage(role: .assistant, parts: [.toolUse(id: "a", name: "read", input: [:]), .toolUse(id: "b", name: "read", input: [:])], dbMessageId: "calls")
        var results = AgentMessage(role: .user, parts: [.toolResult(id: "a", name: "read", content: "first", isError: false), .toolResult(id: "b", name: "read", content: "second", isError: false)])
        XCTAssertNil(R29continuity41Dispatch.requestSegment(in: [goal, tools, results], freshUser: goal.anchorId, limit: 3))
        results.dbMessageId = "results"
        let next = try XCTUnwrap(R29continuity41Dispatch.requestSegment(in: [goal, tools, results], freshUser: goal.anchorId, limit: 3))
        XCTAssertEqual(next.count, 1)
        guard case .text(let ledger) = next[0].parts[0] else { return XCTFail("No ledger") }
        XCTAssertTrue(ledger.contains("first") && ledger.contains("second"))
    }
}
