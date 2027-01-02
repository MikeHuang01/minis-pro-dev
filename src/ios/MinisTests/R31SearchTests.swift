import XCTest
@testable import Minis

final class R31SearchTests: XCTestCase {
    func testAutomaticRequiresExplicitOptInAndConfiguredSearch() {
        for provider in ["tavily", "brave", "exa"] {
            XCTAssertEqual(route("automatic", provider, nil), "off")
            XCTAssertEqual(route("automatic", provider, false), "off")
            XCTAssertEqual(route("automatic", provider, true), provider)
            XCTAssertEqual(route("", provider, true), provider)
        }
        XCTAssertEqual(route("automatic", nil, true), "off")
        XCTAssertEqual(route("automatic", "none", true), "off")
    }

    func testLegacyManualChoiceAndExplicitOff() {
        XCTAssertEqual(route("brave", "brave", nil), "brave")
        XCTAssertEqual(route("brave", "brave", false), "off")
        XCTAssertEqual(route("brave", "exa", true), "off")
        XCTAssertEqual(route("exa", "exa", true), "exa")
        XCTAssertEqual(route("automatic", "exa", true), "exa")
        XCTAssertEqual(route("off", "exa", true), "off")
    }

    func testEnableOnlyPersistsAfterConfigurationAndRespectsBothGates() {
        XCTAssertNil(activation("automatic", nil))
        XCTAssertEqual(activation("automatic", "exa"), "automatic")
        XCTAssertEqual(activation("off", "tavily"), "automatic")
        XCTAssertEqual(activation("brave", "brave"), "brave")
        XCTAssertNil(activation("brave", "tavily"))
        XCTAssertNil(activation("automatic", "exa", global: false))
        XCTAssertNil(activation("automatic", "exa", provider: false))
    }

    func testExplicitValidAdapterSelectionEnablesOnlyWithBothGates() {
        for provider in ["tavily", "brave", "exa"] {
            XCTAssertTrue(WebSearchPolicy.regionalSelectionEnables(choice: provider,
                                                                    configuredProvider: provider,
                                                                    globalEnabled: true,
                                                                    providerEnabled: true))
            XCTAssertFalse(WebSearchPolicy.regionalSelectionEnables(choice: provider,
                                                                     configuredProvider: provider == "exa" ? "brave" : "exa",
                                                                     globalEnabled: true,
                                                                     providerEnabled: true))
            XCTAssertFalse(WebSearchPolicy.regionalSelectionEnables(choice: provider,
                                                                     configuredProvider: provider,
                                                                     globalEnabled: false,
                                                                     providerEnabled: true))
            XCTAssertFalse(WebSearchPolicy.regionalSelectionEnables(choice: provider,
                                                                     configuredProvider: provider,
                                                                     globalEnabled: true,
                                                                     providerEnabled: false))
        }
        XCTAssertFalse(WebSearchPolicy.regionalSelectionEnables(choice: "automatic", configuredProvider: "tavily",
                                                                 globalEnabled: true, providerEnabled: true))
        XCTAssertFalse(WebSearchPolicy.regionalSelectionEnables(choice: "off", configuredProvider: "tavily",
                                                                 globalEnabled: true, providerEnabled: true))
    }

    func testSubscriptionsCannotRouteToNativeAdapters() {
        for native in WebSearchPolicy.nativeAdapters {
            XCTAssertEqual(route(native, "tavily", true), "off")
            XCTAssertEqual(route("automatic", native, true), "off")
        }
        for region in R25Region.allCases {
            XCTAssertTrue(WebSearchService.requiresIndependentSearch(providerId: R26Pool.instanceID(region)))
        }
        let legacyID = "r25-workbuddy-" + String(repeating: "a", count: 64)
        XCTAssertTrue(WebSearchService.requiresIndependentSearch(providerId: legacyID))
        XCTAssertFalse(WebSearchService.requiresIndependentSearch(providerId: "ordinary-provider"))
    }

    func testRegionalDisplayOrderRoundTripsAndRecoversFromStaleValues() {
        XCTAssertEqual(R31RegionOrder.decode(""), [.cn, .global])
        let saved = R31RegionOrder.encode([.global, .cn])
        XCTAssertEqual(saved, "global,cn")
        XCTAssertEqual(R31RegionOrder.decode(saved), [.global, .cn])
        XCTAssertEqual(R31RegionOrder.decode("global,unknown,global"), [.global, .cn])
    }

    private func route(_ override: String, _ configured: String?, _ enabled: Bool?) -> String {
        WebSearchPolicy.regionalAdapter(override: override, configuredProvider: configured, explicitEnabled: enabled)
    }

    private func activation(_ choice: String, _ configured: String?, global: Bool = true, provider: Bool = true) -> String? {
        WebSearchPolicy.regionalActivationOverride(choice: choice, configuredProvider: configured,
                                                  globalEnabled: global, providerEnabled: provider)
    }
}
