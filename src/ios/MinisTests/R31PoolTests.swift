import Foundation
import XCTest
@testable import Minis

final class R31PoolTests: XCTestCase {
    func testOldMetadataOptInIsNotCarriedOver() throws {
        let suite = "R31PoolTests.metadata." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: R31TestPolicy.autoMetadataKey))
        defaults.set(true, forKey: R31TestPolicy.previousAutoMetadataKey)
        R31TestPolicy.migrateAutoMetadata(in: defaults)
        XCTAssertFalse(defaults.bool(forKey: R31TestPolicy.autoMetadataKey))
        XCTAssertNil(defaults.object(forKey: R31TestPolicy.previousAutoMetadataKey))
        defaults.set(true, forKey: R31TestPolicy.autoMetadataKey)
        defaults.set(true, forKey: R31TestPolicy.previousAutoMetadataKey)
        R31TestPolicy.migrateAutoMetadata(in: defaults)
        XCTAssertTrue(defaults.bool(forKey: R31TestPolicy.autoMetadataKey))
    }

    func testManualTestBecomesStaleAtExactly24Hours() {
        let date = Date(timeIntervalSince1970: 10_000)
        XCTAssertFalse(R31TestPolicy.isStale(date, at: date.addingTimeInterval(86_399)))
        XCTAssertTrue(R31TestPolicy.isStale(date, at: date.addingTimeInterval(86_400)))
        XCTAssertTrue(R31TestPolicy.isStale(date, at: date.addingTimeInterval(86_401)))
    }

    func testFreeSelectionIsPerAccountAndNeverGuesses() {
        let available = ["unknown", "paid", "free"]
        let prices: [String: R31TestPolicy.Price] = ["paid": .init(reportedFree: false), "free": .init(reportedFree: true)]
        XCTAssertEqual(R31TestPolicy.chooseModel(target: .freeOnly, available: available, prices: prices), "free")
        XCTAssertNil(R31TestPolicy.chooseModel(target: .freeOnly, available: available, prices: ["free": .init(reportedFree: nil)]))
        XCTAssertNil(R31TestPolicy.chooseModel(target: .exact("unavailable"), available: available, prices: prices))
        XCTAssertEqual(R31TestPolicy.chooseModel(target: .exact("unknown"), available: available, prices: prices), "unknown")
    }

    func testPriceConfirmationWithMixedBatchScopes() {
        let version = UUID()
        let free = scope(account: "first", version: version)
        let paid = scope(account: "second", version: version)
        let unknown = scope(account: "third", version: version)
        XCTAssertFalse(R31TestPolicy.needsConfirmation(price: .free, scope: free, authorized: []))
        XCTAssertTrue(R31TestPolicy.needsConfirmation(price: .paid, scope: paid, authorized: []))
        XCTAssertTrue(R31TestPolicy.needsConfirmation(price: .unknown, scope: unknown, authorized: [paid]))
        XCTAssertFalse(R31TestPolicy.needsConfirmation(price: .paid, scope: paid, authorized: [paid]))
        XCTAssertFalse(R31TestPolicy.needsConfirmation(price: .unknown, scope: unknown, authorized: [unknown]))
    }

    func testApprovalNeverCrossesRegionAccountVersionOrFollowedModel() {
        let version = UUID()
        let approved = scope(version: version, model: "first-model")
        let lastModelAtStart = R31TestPolicy.Target(choice: "auto", lastModel: "first-model")
        let lastModelNow = R31TestPolicy.Target(choice: "auto", lastModel: "second-model")
        XCTAssertEqual(lastModelAtStart, .exact("first-model"))
        XCTAssertEqual(lastModelNow, .exact("second-model"))
        XCTAssertEqual(R31TestPolicy.Target(choice: "auto", lastModel: nil), .freeOnly)
        XCTAssertEqual(R31TestPolicy.Target(choice: "id:explicit", lastModel: "second-model"), .exact("explicit"))
        for changed in [scope(region: .global, version: version, model: "first-model"),
                        scope(account: "other", version: version, model: "first-model"),
                        scope(version: UUID(), model: "first-model"),
                        scope(version: nil, model: "first-model"),
                        scope(version: version, model: "second-model")] {
            XCTAssertTrue(R31TestPolicy.needsConfirmation(price: .paid, scope: changed, authorized: [approved]))
        }
    }

    func testLegacyAndOtherRegionScopesAreNotPersisted() throws {
        let modern = scope(version: UUID())
        let legacy = scope(version: nil)
        let otherRegion = scope(region: .global, version: UUID())
        let durable = R31TestPolicy.durableScopes([modern, legacy, otherRegion], region: .cn)
        let data = try JSONEncoder().encode(durable)
        XCTAssertEqual(try JSONDecoder().decode(Set<R31TestPolicy.Scope>.self, from: data), [modern])
    }

    func testAccountOrderHandlesNewDeletedAndDuplicateIDs() {
        XCTAssertEqual(R31TestPolicy.orderedIDs(current: ["a", "b", "new"], saved: ["deleted", "b", "b", "a"]),
                       ["b", "a", "new"])
        XCTAssertEqual(R31TestPolicy.orderedIDs(current: ["b", "a"], saved: []), ["b", "a"])
    }

    func testAutomaticPoolModesIgnoreStoredManualChoiceAndPreserveBillingScope() {
        let choice = "id:manual-model"
        let version = UUID()
        let priorManualApproval = scope(version: version, model: "manual-model")
        for policy in [R26Pool.Policy.smart, .roundRobin] {
            let followed = R32PoolUIFeedback.testTarget(policy: policy, manualChoice: choice, lastModel: "recent-chat")
            XCTAssertEqual(followed, .exact("recent-chat"))
            XCTAssertEqual(R32PoolUIFeedback.testTarget(policy: policy, manualChoice: choice, lastModel: nil), .freeOnly)
            XCTAssertEqual(R32PoolUIFeedback.testTarget(policy: policy, manualChoice: "free", lastModel: "recent-chat"), followed)
            XCTAssertTrue(R31TestPolicy.needsConfirmation(price: .paid, scope: scope(version: version, model: "recent-chat"),
                                                            authorized: [priorManualApproval]))
        }
        XCTAssertEqual(R32PoolUIFeedback.testTarget(policy: .manual, manualChoice: choice, lastModel: "recent-chat"), .exact("manual-model"))
    }

    func testPoolFeedbackReportsSuccessPartialFailureAndCancellation() {
        XCTAssertTrue(R32PoolUIFeedback.directory(succeeded: 2, failed: 0, skipped: 0, cancelled: false).isSuccess)
        XCTAssertFalse(R32PoolUIFeedback.directory(succeeded: 1, failed: 1, skipped: 0, cancelled: false).isSuccess)
        XCTAssertTrue(R32PoolUIFeedback.directory(succeeded: 0, failed: 1, skipped: 0, cancelled: false).message.contains("失败") ||
                      R32PoolUIFeedback.directory(succeeded: 0, failed: 1, skipped: 0, cancelled: false).message.contains("failed"))
        XCTAssertFalse(R32PoolUIFeedback.directory(succeeded: 1, failed: 0, skipped: 0, cancelled: true).isSuccess)
        XCTAssertTrue(R32PoolUIFeedback.testSummary(passed: 1, failed: 1, skipped: 0).contains("部分成功") ||
                      R32PoolUIFeedback.testSummary(passed: 1, failed: 1, skipped: 0).contains("partially"))
    }

    private func scope(region: R25Region = .cn, account: String = "account", version: UUID?,
                       model: String = "model") -> R31TestPolicy.Scope {
        .init(region: region, accountID: account, authorizationVersion: version, modelID: model)
    }
}
