import XCTest
@testable import Minis

final class R30RegionTests: XCTestCase {
    @MainActor func testZeroModelRegionsOfferIndependentSettings() throws {
        for region in R25Region.allCases {
            let id = R26Pool.instanceID(region)
            let draft = try XCTUnwrap(ProviderConfigStore.settingsInstance(for: id, existing: nil))
            XCTAssertEqual(draft.id, id)
            XCTAssertTrue(draft.supportsCustomUserAgent)
            XCTAssertEqual(draft.effectiveCustomBaseURL, R25Buddy.base(region))
            XCTAssertFalse(draft.appendV1Suffix)
            XCTAssertTrue(draft.isEnabled)
            XCTAssertNil(draft.effectiveCustomUserAgent)
        }
        XCTAssertNil(ProviderConfigStore.settingsInstance(for: "ordinary", existing: nil))
    }

    @MainActor func testDisabledRegionKeepsSettingsAndDoesNotCrossRegions() throws {
        var stored = ProviderConfigStore.regionalInstance(.global)
        stored.customUserAgent = "Minis/Tests"
        stored.isEnabled = false
        let loaded = try XCTUnwrap(ProviderConfigStore.settingsInstance(for: stored.id, existing: stored))
        XCTAssertFalse(loaded.isEnabled)
        XCTAssertEqual(loaded.effectiveCustomUserAgent, "Minis/Tests")
        XCTAssertEqual(loaded.createdAt, stored.createdAt)
        XCTAssertNil(ProviderConfigStore.settingsInstance(for: R26Pool.instanceID(.cn), existing: stored))
    }

    @MainActor func testGreenRequiresEnabledInstanceAndBothMembersAndModels() {
        for enabled in [true, false] {
            for members in [0, 2] {
                for models in [0, 1] {
                    let active = R26SubscriptionRegionLink.isActive(enabled: enabled, members: members, modelCount: models)
                    XCTAssertEqual(active, enabled && members == 2 && models == 1)
                }
            }
        }
    }
}
