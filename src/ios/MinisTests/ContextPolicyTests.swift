import XCTest
@testable import Minis

final class ContextPolicyTests: XCTestCase {
    func testPercentageRangeHonorsSavedTokenModeAndEffectiveIdleLimit() {
        func limit(_ percent: Int, tokens: Int = 0) -> Int? {
            AutoCompactSetting.rangeLimit(window: 100_003, waitLine: 85_000, idleLine: 75_000, tokens: tokens, percent: percent)
        }
        XCTAssertEqual(limit(40), 40_001)
        XCTAssertEqual(limit(90), 74_999)
        XCTAssertEqual(limit(40, tokens: 33_000), 33_000)
        XCTAssertEqual(limit(Int.max), 50_001)
    }

    func testCompactionRangeIsBoundedPerWindowAndNotATrigger() {
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 128_000, waitLine: 108_000, idleLine: 95_200, tokens: 0), 64_000)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 128_000, waitLine: 108_000, idleLine: 50_000, tokens: 0), 49_999)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 128_000, waitLine: 108_000, idleLine: nil, tokens: 120_000), 107_999)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 200_000, waitLine: 170_000, idleLine: 150_000, tokens: 120_000), 120_000)
        XCTAssertNil(AutoCompactSetting.rangeLimit(window: 32_000, waitLine: 0, idleLine: nil, tokens: 0))
        XCTAssertEqual(AutoCompactSetting.editedRange(thousands: "32", before: 32_001), 32_000)
        XCTAssertNil(AutoCompactSetting.editedRange(thousands: "32", before: 32_000))
        for bad in ["", "0", "1.5", "-1", "100001", String(Int.max)] {
            XCTAssertNil(AutoCompactSetting.editedRange(thousands: bad, before: nil))
        }
    }

    @MainActor func testAutomaticCompactRangeKeepsOversizeToolTurnAndRestoresTail() throws {
        let history = [
            AgentMessage(role: .user, parts: [.text("first")], dbMessageId: "u1"),
            AgentMessage(role: .assistant, parts: [.text("done")], dbMessageId: "a1"),
            AgentMessage(role: .user, parts: [.text("keep this request")], dbMessageId: "u2"),
            AgentMessage(role: .assistant, parts: [.toolUse(id: "c", name: "t", input: [:])], dbMessageId: "call"),
            AgentMessage(role: .user, parts: [.toolResult(id: "c", name: "t", content: "OK", isError: false)], dbMessageId: "result"),
            AgentMessage(role: .assistant, parts: [.text("second done")], dbMessageId: "a2")
        ]
        let persisted = Set(history.compactMap(\.dbMessageId))
        let budget = ContextSizeMeter.estimateTokens(history)
        let end = try XCTUnwrap(AIChatViewModel.automaticCompactEnd(in: history, from: 0, through: 5,
            budget: budget - 1, persisted: persisted, inFlight: false))
        XCTAssertEqual(end, 2)
        XCTAssertEqual(AIChatViewModel.automaticCompactEnd(in: history, from: 0, through: 5,
            budget: budget, persisted: persisted, inFlight: true), 2)
        XCTAssertEqual(AIChatViewModel.automaticCompactEnd(in: history, from: 2, through: 5,
            budget: budget, persisted: persisted, inFlight: false), 6)
        XCTAssertNil(AIChatViewModel.automaticCompactEnd(in: history, from: 0, through: 5,
            budget: 1, persisted: persisted, inFlight: false))
        XCTAssertNil(AIChatViewModel.automaticCompactEnd(in: history, from: 0, through: 5,
            budget: budget, persisted: [], inFlight: false))
        var broken = history
        broken.remove(at: 4)
        XCTAssertEqual(AIChatViewModel.automaticCompactEnd(in: broken, from: 0, through: 4,
            budget: budget, persisted: persisted, inFlight: false), 2)
        let marker = CompactMarker(id: "marker", sessionId: "s", summary: "FIRST SUMMARY", firstKeptSortOrder: 0,
            compactedCount: end, createdAt: Date(), uiBoundarySortOrder: nil, boundaryMessageId: nil,
            firstKeptMessageId: nil, lastCompactedMessageId: history[end - 1].dbMessageId, version: 2)
        let helpers = AIChatViewModel.EffectiveHistoryHelpers(
            walkBack: { AIChatViewModel.walkBackUserTurnsBounded(in: history, anchorIdx: $0, maxUserTextTurns: $1, maxMessages: $2) },
            nthFromLastUserText: { AIChatViewModel.indexOfNthFromLastUserText($0, upToIncluding: history.count - 1, in: history) },
            trimWarmUp: { _, _, _ in ([], true) })
        var drop: [String: Int] = [:]
        let restored = AIChatViewModel.effectiveHistory(history, marker: marker, warmUpDrop: &drop, helpers: helpers)
        XCTAssertEqual(restored.map(\.anchorId), history[end...].map(\.anchorId))
        let parts = try XCTUnwrap(restored.first).parts
        XCTAssertTrue(parts.contains { if case .text(let v) = $0 { return v.contains("FIRST SUMMARY") }; return false })
        XCTAssertTrue(parts.contains { if case .text(let v) = $0 { return v == "keep this request" }; return false })
        XCTAssertEqual(history[end].parts.count, 1)
    }

    func testIdleSummaryAutomaticAndWaitMargin() {
        let model = AutoCompactSetting.Preview(name: "Large", native: 1_050_000, groupLimit: nil)
        XCTAssertEqual(model.threshold(.percent(0)), 892_500)
        XCTAssertEqual(model.idleSummaryThreshold(.percent(0)), 787_500)
        XCTAssertEqual(model.idleSummaryThreshold(.tokens(900_000)), 682_500)
        XCTAssertEqual(model.idleSummaryThreshold(.tokens(150_000)), 150_000)
        XCTAssertEqual(model.idleSummaryThreshold(.percent(0), waitLine: 420_000), 315_000)
        XCTAssertEqual(model.idleSummaryThreshold(.percent(0), waitLine: 200_000), 95_000)
        XCTAssertNil(model.idleSummaryThreshold(.percent(0), waitLine: 124_999))
    }

    func testIdleSummaryBoundaryAndSmallWindow() {
        let automatic = AutoCompactSetting.IdleSummaryTrigger.percent(0)
        XCTAssertEqual(automatic.line(window: 400_000, waitLine: 340_000), 300_000)
        XCTAssertEqual(automatic.line(window: 400_001, waitLine: 340_000), 299_999)
        XCTAssertNil(automatic.line(window: 32_000, waitLine: 28_000))
        XCTAssertEqual(automatic.line(window: 100_001, waitLine: 60_000), 49_999)
        XCTAssertNil(automatic.line(window: 128_000, waitLine: 0))
    }


    func testContextPreviewMatchesRecordedAutomaticAndFixedValues() {
        let model = AutoCompactSetting.Preview(name: "Example", native: 1_050_000, groupLimit: nil)
        XCTAssertEqual(model.threshold(.percent(0)), 892_500)
        XCTAssertEqual(model.suggestedTokens, 892_000)
        XCTAssertEqual(model.threshold(.tokens(model.suggestedTokens)), 892_000)
        XCTAssertEqual(AutoCompactSetting.tokenLabel(model.window), "1.1M")
        XCTAssertEqual(AutoCompactSetting.tokenLabel(892_500), "892.5k")
        XCTAssertEqual(AutoCompactSetting.tokenLabel(892_000), "892k")
        XCTAssertEqual(AutoCompactSetting.tokenLabel(0), "—")
    }

    func testContextPreviewHonorsGroupLimitAndFallsBackForSmallModels() {
        let capped = AutoCompactSetting.Preview(name: "Group", native: 1_050_000, groupLimit: 128_000)
        XCTAssertTrue(capped.capped)
        XCTAssertEqual(capped.window, 128_000)
        XCTAssertEqual(capped.threshold(.tokens(892_000)), capped.threshold(.percent(0)))
        XCTAssertEqual(capped.threshold(.tokens(60_000)), 60_000)
        let small = AutoCompactSetting.Preview(name: "Small", native: 32_000, groupLimit: 1_000_000)
        XCTAssertFalse(small.capped)
        XCTAssertEqual(small.window, 32_000)
        XCTAssertEqual(small.threshold(.tokens(60_000)), 0)
        XCTAssertEqual(small.suggestedTokens, 60_000)
    }

    func testManagedRequestGuardFollowsFixedValueAndSafetyFallback() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AutoCompactSetting.fixedKey)
        defaults.set(892_000, forKey: AutoCompactSetting.tokenKey)
        let trigger = AutoCompactSetting.Trigger.current(defaults)
        for (window, cap, line) in [(1_050_000, false, 892_000), (128_000, false, 108_000),
                                    (128_000, true, 108_800), (32_000, true, 27_200)] {
            let policy = ContextPolicy.managed(contextWindow: window, isUserCap: cap, trigger: trigger)
            XCTAssertEqual(policy.compactThreshold, line)
            XCTAssertEqual(policy.check(estimatedTokens: line - 1, contextWindow: window), .ok)
            XCTAssertEqual(policy.check(estimatedTokens: line, contextWindow: window), .needsCompact)
        }
        XCTAssertEqual(defaults.integer(forKey: AutoCompactSetting.tokenKey), 892_000)
    }

    func testFixedTokenEditorLimitsWithoutChangingExistingPreferences() {
        XCTAssertEqual(AutoCompactSetting.editedTokens(thousands: "892"), 892_000)
        XCTAssertEqual(AutoCompactSetting.editedTokens(thousands: "60"), 60_000)
        XCTAssertEqual(AutoCompactSetting.editedTokens(thousands: "100000"), 100_000_000)
        for text in ["59", "", "-1", "100001", "60.5", String(Int.max)] {
            XCTAssertNil(AutoCompactSetting.editedTokens(thousands: text))
        }
        XCTAssertEqual(AutoCompactSetting.Trigger.tokens(42_389).line(window: 1_050_000), 42_389)
        XCTAssertEqual(AutoCompactSetting.Trigger.tokens(64_000).line(window: 1_050_000), 64_000)
    }

    func testManagedContextUsesSameTriggerForPreviewAndRequests() {
        let p = ContextPolicy.managed(contextWindow: 1_050_000, isUserCap: false, trigger: .percent(0))
        XCTAssertEqual(p.compactThreshold, 892_500)
        XCTAssertEqual(p.check(estimatedTokens: 892_499, contextWindow: 1_050_000), .ok)
        XCTAssertEqual(p.check(estimatedTokens: 892_500, contextWindow: 1_050_000), .needsCompact)
        XCTAssertEqual(ContextPolicy.managed(contextWindow: 128_000, isUserCap: false, trigger: .percent(0)).compactThreshold, 108_000)
        XCTAssertEqual(ContextPolicy.managed(contextWindow: 32_000, isUserCap: false, trigger: .tokens(16_000)).compactThreshold, 0)
        XCTAssertEqual(ContextPolicy.managed(contextWindow: 32_000, isUserCap: true, trigger: .tokens(64_000)).compactThreshold, 27_200)
        XCTAssertEqual(ContextPolicy.managed(contextWindow: 200_000, isUserCap: false, trigger: .tokens(42_000)).compactThreshold, 42_000)
        XCTAssertEqual(AutoCompactSetting.Trigger.percent(Int.max).line(window: 200_000), 170_000)
        XCTAssertEqual(AutoCompactSetting.Trigger.tokens(-1).line(window: 200_000), 170_000)
    }

    func testContextPreferencesMigrateWithoutEnablingBackgroundRequests() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AutoCompactSetting.mode(defaults), .ask)
        defaults.set(true, forKey: AutoCompactSetting.legacyKey)
        XCTAssertEqual(AutoCompactSetting.mode(defaults), .standard)
        defaults.set(90, forKey: AutoCompactSetting.key)
        XCTAssertEqual(AutoCompactSetting.Trigger.current(defaults).line(window: 1_000_000), 900_000)
        AutoCompactSetting.select(.seamless, in: defaults)
        XCTAssertEqual(AutoCompactSetting.mode(defaults), .seamless)
        defaults.set(true, forKey: AutoCompactSetting.fixedKey)
        defaults.set(72_000, forKey: AutoCompactSetting.tokenKey)
        XCTAssertEqual(AutoCompactSetting.Trigger.current(defaults), .tokens(72_000))
        defaults.set(false, forKey: AutoCompactSetting.fixedKey)
        XCTAssertEqual(AutoCompactSetting.Trigger.current(defaults), .percent(90))
        AutoCompactSetting.select(.ask, in: defaults)
        XCTAssertFalse(defaults.bool(forKey: AutoCompactSetting.legacyKey))
        XCTAssertEqual(AutoCompactSetting.mode(defaults), .ask)
    }

    // MARK: - Tier Classification

    func testTier_below32K() {
        let policy = ContextPolicy(contextWindow: 16_000)
        XCTAssertEqual(policy.offloadThreshold, 0, "< 32K: offload disabled")
        XCTAssertEqual(policy.offloadTarget, 0)
        XCTAssertEqual(policy.compactThreshold, 0, "< 32K: compact disabled")
        XCTAssertTrue(policy.exhaustedOnly)
        XCTAssertFalse(policy.manualCompactAllowed)
    }

    func testTier_exactly32K() {
        let policy = ContextPolicy(contextWindow: 32_000)
        XCTAssertEqual(policy.offloadThreshold, 22_000, "32K: offload at remaining ≤ 10K")
        XCTAssertEqual(policy.offloadTarget, 17_000)
        XCTAssertEqual(policy.compactThreshold, 0, "32K–64K: no auto-compact")
        XCTAssertTrue(policy.exhaustedOnly)
        XCTAssertTrue(policy.manualCompactAllowed)
    }

    func testTier_48K() {
        let policy = ContextPolicy(contextWindow: 48_000)
        XCTAssertEqual(policy.offloadThreshold, 38_000)
        XCTAssertEqual(policy.offloadTarget, 33_000)
        XCTAssertEqual(policy.compactThreshold, 0)
        XCTAssertTrue(policy.exhaustedOnly)
        XCTAssertTrue(policy.manualCompactAllowed)
    }

    func testTier_exactly64K() {
        let policy = ContextPolicy(contextWindow: 64_000)
        XCTAssertEqual(policy.offloadThreshold, 44_000, "64K: offload at remaining ≤ 20K")
        XCTAssertEqual(policy.offloadTarget, 34_000)
        XCTAssertEqual(policy.compactThreshold, 54_000, "64K: compact at remaining ≤ 10K")
        XCTAssertFalse(policy.exhaustedOnly)
        XCTAssertTrue(policy.manualCompactAllowed)
    }

    func testTier_100K() {
        let policy = ContextPolicy(contextWindow: 100_000)
        XCTAssertEqual(policy.offloadThreshold, 80_000)
        XCTAssertEqual(policy.offloadTarget, 70_000)
        XCTAssertEqual(policy.compactThreshold, 90_000)
        XCTAssertFalse(policy.exhaustedOnly)
    }

    func testTier_exactly128K() {
        let policy = ContextPolicy(contextWindow: 128_000)
        XCTAssertEqual(policy.offloadThreshold, 88_000, "128K: offload at remaining ≤ 40K")
        XCTAssertEqual(policy.offloadTarget, 68_000)
        XCTAssertEqual(policy.compactThreshold, 108_000, "128K: compact at remaining ≤ 20K")
        XCTAssertFalse(policy.exhaustedOnly)
    }

    func testTier_200K() {
        let policy = ContextPolicy(contextWindow: 200_000)
        XCTAssertEqual(policy.offloadThreshold, 160_000)
        XCTAssertEqual(policy.offloadTarget, 140_000)
        XCTAssertEqual(policy.compactThreshold, 180_000)
        XCTAssertFalse(policy.exhaustedOnly)
        XCTAssertTrue(policy.manualCompactAllowed)
    }

    func testTier_1M() {
        let policy = ContextPolicy(contextWindow: 1_000_000)
        XCTAssertEqual(policy.offloadThreshold, 960_000)
        XCTAssertEqual(policy.offloadTarget, 940_000)
        XCTAssertEqual(policy.compactThreshold, 980_000)
    }

    // MARK: - Boundary: Tier Edges

    func testBoundary_31999() {
        let policy = ContextPolicy(contextWindow: 31_999)
        XCTAssertEqual(policy.offloadThreshold, 0, "31999 is < 32K tier")
        XCTAssertTrue(policy.exhaustedOnly)
        XCTAssertFalse(policy.manualCompactAllowed)
    }

    func testBoundary_63999() {
        let policy = ContextPolicy(contextWindow: 63_999)
        XCTAssertEqual(policy.offloadThreshold, 53_999)
        XCTAssertEqual(policy.compactThreshold, 0)
        XCTAssertTrue(policy.exhaustedOnly)
    }

    func testBoundary_127999() {
        let policy = ContextPolicy(contextWindow: 127_999)
        XCTAssertEqual(policy.offloadThreshold, 107_999)
        XCTAssertEqual(policy.compactThreshold, 117_999)
        XCTAssertFalse(policy.exhaustedOnly)
    }

    // MARK: - check() Behavior

    func testCheck_ok_128Kplus() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        XCTAssertEqual(policy.check(estimatedTokens: 100_000, contextWindow: w), .ok)
    }

    func testCheck_needsCompact_128Kplus() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        XCTAssertEqual(policy.check(estimatedTokens: 180_000, contextWindow: w), .needsCompact)
        XCTAssertEqual(policy.check(estimatedTokens: 195_000, contextWindow: w), .needsCompact)
    }

    func testCheck_justBelowCompact_128Kplus() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        XCTAssertEqual(policy.check(estimatedTokens: 179_999, contextWindow: w), .ok)
    }

    func testCheck_exhausted_below32K() {
        let w = 16_000
        let policy = ContextPolicy(contextWindow: w)
        // exhaustedThreshold = 90% of 16K = 14_400
        XCTAssertEqual(policy.check(estimatedTokens: 14_400, contextWindow: w), .exhausted)
        XCTAssertEqual(policy.check(estimatedTokens: 15_000, contextWindow: w), .exhausted)
    }

    func testCheck_ok_below32K() {
        let w = 16_000
        let policy = ContextPolicy(contextWindow: w)
        XCTAssertEqual(policy.check(estimatedTokens: 10_000, contextWindow: w), .ok)
        XCTAssertEqual(policy.check(estimatedTokens: 14_399, contextWindow: w), .ok)
    }

    func testCheck_exhausted_32_64K() {
        let w = 48_000
        let policy = ContextPolicy(contextWindow: w)
        // exhaustedThreshold = offloadThreshold = 38_000
        XCTAssertEqual(policy.check(estimatedTokens: 38_000, contextWindow: w), .exhausted)
        XCTAssertEqual(policy.check(estimatedTokens: 47_000, contextWindow: w), .exhausted)
    }

    func testCheck_ok_32_64K() {
        let w = 48_000
        let policy = ContextPolicy(contextWindow: w)
        XCTAssertEqual(policy.check(estimatedTokens: 37_999, contextWindow: w), .ok)
    }

    func testCheck_64_128K_offloadZoneDoesNotTriggerCompact() {
        let w = 100_000
        let policy = ContextPolicy(contextWindow: w)
        // offloadThreshold = 80K, compactThreshold = 90K
        // At 85K: above offload, below compact → check returns .ok
        XCTAssertEqual(policy.check(estimatedTokens: 85_000, contextWindow: w), .ok)
        // At 90K: hits compact
        XCTAssertEqual(policy.check(estimatedTokens: 90_000, contextWindow: w), .needsCompact)
    }

    func testCheck_neverReturnsExhausted_for64Kplus() {
        for w in [64_000, 100_000, 128_000, 200_000, 1_000_000] {
            let policy = ContextPolicy(contextWindow: w)
            let almostFull = w - 1
            let result = policy.check(estimatedTokens: almostFull, contextWindow: w)
            XCTAssertNotEqual(result, .exhausted, "window=\(w) should not return .exhausted")
        }
    }

    // MARK: - shouldOffload()

    func testShouldOffload_disabled_below32K() {
        let policy = ContextPolicy(contextWindow: 16_000)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 15_000))
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 16_000))
    }

    func testShouldOffload_triggers_32_64K() {
        let policy = ContextPolicy(contextWindow: 48_000)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 37_999))
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: 38_000))
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: 45_000))
    }

    func testShouldOffload_triggers_128Kplus() {
        let policy = ContextPolicy(contextWindow: 200_000)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 159_999))
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: 160_000))
    }

    // MARK: - Hysteresis: Offload threshold → target gap prevents re-trigger

    func testOffloadHysteresis_32_64K() {
        let w = 48_000
        let policy = ContextPolicy(contextWindow: w)
        // After offloading to target (33K), should NOT re-trigger (threshold 38K)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget),
                       "After offloading to target, should not immediately re-trigger")
        // Gap = 5K — even adding a few thousand tokens won't re-trigger
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget + 4_999))
    }

    func testOffloadHysteresis_64_128K() {
        let w = 100_000
        let policy = ContextPolicy(contextWindow: w)
        // Gap = 10K
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget))
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget + 9_999))
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: policy.offloadTarget + 10_000))
    }

    func testOffloadHysteresis_128Kplus() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        // Gap = 20K
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget))
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: policy.offloadTarget + 19_999))
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: policy.offloadTarget + 20_000))
    }

    // MARK: - Compact after compact: summary still within threshold

    func testCompactNotRetriggered_whenSummaryBelowThreshold() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        // After compact, summary ~10K + kept messages ~20K = ~30K total
        // compactThreshold = 180K — way above, so no re-trigger
        XCTAssertEqual(policy.check(estimatedTokens: 30_000, contextWindow: w), .ok)
    }

    func testCompactNotRetriggered_evenLargeSummary() {
        let w = 128_000
        let policy = ContextPolicy(contextWindow: w)
        // compactThreshold = 108K
        XCTAssertEqual(policy.check(estimatedTokens: 100_000, contextWindow: w), .ok)
        // Only re-triggers at 108K
        XCTAssertEqual(policy.check(estimatedTokens: 108_000, contextWindow: w), .needsCompact)
    }

    // MARK: - Repeated Offload Protection (full scenario)

    func testRepeatedOffload_doesNotOscillate() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        // offloadThreshold = 160K, offloadTarget = 140K

        // Tokens at 165K → triggers offload
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: 165_000))

        // After offload reduces to target (140K)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 140_000))

        // Model generates ~5K more tokens per iteration
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 145_000))
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 150_000))
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: 155_000))

        // Only re-triggers once gap is fully consumed
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: 160_000))
    }

    func testRepeatedCompact_doesNotOscillate() {
        let w = 200_000
        let policy = ContextPolicy(contextWindow: w)
        // compactThreshold = 180K

        // At 185K → triggers compact
        XCTAssertEqual(policy.check(estimatedTokens: 185_000, contextWindow: w), .needsCompact)

        // After compact, summary + kept messages ~40K
        XCTAssertEqual(policy.check(estimatedTokens: 40_000, contextWindow: w), .ok)

        // Growth to 100K, still fine
        XCTAssertEqual(policy.check(estimatedTokens: 100_000, contextWindow: w), .ok)

        // Only re-triggers at 180K again
        XCTAssertEqual(policy.check(estimatedTokens: 179_999, contextWindow: w), .ok)
        XCTAssertEqual(policy.check(estimatedTokens: 180_000, contextWindow: w), .needsCompact)
    }

    // MARK: - End-to-End: simulated token counts → policy decisions

    func testEndToEnd_128K_belowAllThresholds() {
        let w = 128_000
        let policy = ContextPolicy(contextWindow: w)
        let tokens = 50_000
        XCTAssertEqual(policy.check(estimatedTokens: tokens, contextWindow: w), .ok)
        XCTAssertFalse(policy.shouldOffload(estimatedTokens: tokens))
    }

    func testEndToEnd_128K_triggersOffloadNotCompact() {
        let w = 128_000
        let policy = ContextPolicy(contextWindow: w)
        // 92K: above offload (88K), below compact (108K)
        let tokens = 92_000
        XCTAssertTrue(policy.shouldOffload(estimatedTokens: tokens))
        XCTAssertEqual(policy.check(estimatedTokens: tokens, contextWindow: w), .ok,
                       "Offload zone doesn't trigger compact")
    }

    func testEndToEnd_128K_triggersCompact() {
        let w = 128_000
        let policy = ContextPolicy(contextWindow: w)
        let tokens = 110_000
        XCTAssertEqual(policy.check(estimatedTokens: tokens, contextWindow: w), .needsCompact)
    }

    func testEndToEnd_16K_triggersExhausted() {
        let w = 16_000
        let policy = ContextPolicy(contextWindow: w)
        let tokens = 15_000
        XCTAssertEqual(policy.check(estimatedTokens: tokens, contextWindow: w), .exhausted)
    }

    func testEndToEnd_48K_triggersExhausted() {
        let w = 48_000
        let policy = ContextPolicy(contextWindow: w)
        let tokens = 40_000
        XCTAssertEqual(policy.check(estimatedTokens: tokens, contextWindow: w), .exhausted)
    }

    // MARK: - Zero / Edge Cases

    func testZeroContextWindow() {
        let policy = ContextPolicy(contextWindow: 0)
        XCTAssertEqual(policy.offloadThreshold, 0)
        XCTAssertTrue(policy.exhaustedOnly)
        // 90% of 0 = 0 → any usage triggers exhausted
        XCTAssertEqual(policy.check(estimatedTokens: 0, contextWindow: 0), .exhausted)
    }

    func testVerySmallWindow_8K() {
        let policy = ContextPolicy(contextWindow: 8_192)
        XCTAssertEqual(policy.offloadThreshold, 0, "8K: no offload")
        XCTAssertEqual(policy.compactThreshold, 0, "8K: no compact")
        XCTAssertTrue(policy.exhaustedOnly)
        // 90% of 8192 = 7372
        XCTAssertEqual(policy.check(estimatedTokens: 7_372, contextWindow: 8_192), .exhausted)
        XCTAssertEqual(policy.check(estimatedTokens: 7_371, contextWindow: 8_192), .ok)
    }

    // MARK: - [T-ctx-user-cap] User-chosen group caps

    /// The reported bug: a 32K group cap landed in the 32K–64K tier, whose
    /// `compactThreshold = 0` made `.needsCompact` unreachable, so the session
    /// ran past the cap with no compaction and no block.
    func testUserCap_32K_autoCompactIsAvailable() {
        let policy = ContextPolicy(contextWindow: 32_000, isUserCap: true)
        XCTAssertEqual(policy.compactThreshold, 27_200, "85% of 32K")
        XCTAssertEqual(policy.offloadThreshold, 22_400, "70% of 32K")
        XCTAssertEqual(policy.offloadTarget, 17_600, "55% of 32K")
        XCTAssertFalse(policy.exhaustedOnly)
        XCTAssertTrue(policy.manualCompactAllowed)
        XCTAssertEqual(policy.check(estimatedTokens: 27_200, contextWindow: 32_000), .needsCompact)
        XCTAssertEqual(policy.check(estimatedTokens: 27_199, contextWindow: 32_000), .ok)
    }

    /// Same window, but as a model's NATIVE size — the old tier must be intact,
    /// because a genuinely small model still cannot pay for a summary.
    func testNativeWindow_32K_keepsLegacyTier() {
        let policy = ContextPolicy(contextWindow: 32_000)
        XCTAssertEqual(policy.compactThreshold, 0, "native 32K: unchanged, no auto-compact")
        XCTAssertTrue(policy.exhaustedOnly)
    }

    func testUserCap_128K_proportional() {
        let policy = ContextPolicy(contextWindow: 128_000, isUserCap: true)
        XCTAssertEqual(policy.compactThreshold, 108_800, "85% of 128K")
        XCTAssertEqual(policy.check(estimatedTokens: 108_800, contextWindow: 128_000), .needsCompact)
    }

    /// The screenshot case: 138.8k used against a 128k cap = 108%.
    func testUserCap_128K_overCapCompacts() {
        let policy = ContextPolicy(contextWindow: 128_000, isUserCap: true)
        XCTAssertEqual(policy.check(estimatedTokens: 138_800, contextWindow: 128_000), .needsCompact)
    }

    // MARK: - [T-ctx-overflow-hard-stop] Past the ceiling

    /// Previously `.ok`: an exhausted-only tier answered `.ok` right up to its
    /// advisory line and kept answering `.ok` past 100%, so oversized requests
    /// went out anyway.
    func testOverflow_exhaustedOnlyTier_compactsWhenItCan() {
        let policy = ContextPolicy(contextWindow: 48_000)
        XCTAssertEqual(policy.compactThreshold, 0, "precondition: tier has auto-compact off")
        XCTAssertTrue(policy.manualCompactAllowed, "precondition: a summary is viable here")
        XCTAssertEqual(policy.check(estimatedTokens: 48_000, contextWindow: 48_000), .needsCompact)
        XCTAssertEqual(policy.check(estimatedTokens: 60_000, contextWindow: 48_000), .needsCompact)
    }

    /// Below 32K a summary is not viable at all, so overflow must report
    /// exhausted (prompt the user) rather than attempt a compaction.
    func testOverflow_tinyWindow_reportsExhausted() {
        let policy = ContextPolicy(contextWindow: 8_192)
        XCTAssertFalse(policy.manualCompactAllowed, "precondition: compaction not viable")
        XCTAssertEqual(policy.check(estimatedTokens: 9_000, contextWindow: 8_192), .exhausted)
    }

    /// Overflow handling must not disturb the normal large-window path.
    func testOverflow_largeWindow_stillCompactsViaThreshold() {
        let policy = ContextPolicy(contextWindow: 200_000)
        XCTAssertEqual(policy.check(estimatedTokens: 180_000, contextWindow: 200_000), .needsCompact)
        XCTAssertEqual(policy.check(estimatedTokens: 250_000, contextWindow: 200_000), .needsCompact)
        XCTAssertEqual(policy.check(estimatedTokens: 179_999, contextWindow: 200_000), .ok)
    }
}
