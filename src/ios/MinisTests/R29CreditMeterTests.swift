import XCTest
@testable import Minis

final class R29CreditMeterTests: XCTestCase {
    func testReadOnlyCannotOverrideDisabledMemory() {
        for global in [false, true] {
            let policy = MemoryPolicySnapshot.resolve(policyLoaded: true, expired: false, isHelper: false,
                globalMemoryEnabled: global, rawSessionMemory: true, isEphemeral: false, isBurnEnabled: false,
                suppressMemoryForBurn: false, policyRevision: 1, readOnly: true)
            XCTAssertEqual(policy.recallEnabled, global)
            XCTAssertFalse(policy.longTermWriteEnabled)
            XCTAssertFalse(policy.allowsPersistentMemoryEditing)
        }
    }
    func testInvalidCreditsNeverRenderAsZero() {
        XCTAssertNil(R29CreditRoute.compact(.nan))
        XCTAssertNil(R29CreditRoute.compact(.infinity))
        XCTAssertNil(R29CreditRoute.compact(-1))
        XCTAssertEqual(R29CreditRoute.compact(0), 0.formatted())
        XCTAssertNotNil(R29CreditRoute.compact(1706.02))
    }
    func testRouteIdentityIncludesAccountAndSession() {
        func route(_ session: String, _ account: String) -> R29CreditRoute {
            .init(session: session, instance: "pool", accountID: account, modelID: "m")
        }
        XCTAssertNotEqual(route("s", "a"), route("s", "b"))
        XCTAssertNotEqual(route("s", "a"), route("t", "a"))
    }
}
