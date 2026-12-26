import XCTest
@testable import Minis

@MainActor
final class R198DefinitionStoreTests: XCTestCase {
    private func instance() -> ProviderInstance {
        ProviderInstance(id: UUID().uuidString, label: "Test", providerType: .openAI,
                         credentialType: .apiKey, createdAt: Date())
    }

    func testOwnershipTracksOnlyCreatedRowsAndSurvivesRepeatedSync() throws {
        let p = instance()
        let api = ProviderDefinitionRuntime.BotModel(id: "api")
        let new = ProviderDefinitionRuntime.BotModel(id: "new")
        let original = ModelEntry(providerInstanceId: p.id,
                                  model: ProviderConfigStore.definitionLLMModel(from: api, instance: p))
        let first = ProviderConfigStore.definitionModelChanges(instance: p, entries: [original],
                                                               provided: [api, new, new], previous: [:], vendorIDs: [])
        let created = try XCTUnwrap(first.added.first)
        XCTAssertEqual(first.added.count, 1)
        XCTAssertEqual(first.owned, ["new": created.uuid])
        let again = ProviderConfigStore.definitionModelChanges(instance: p, entries: [original, created],
                                                               provided: [api, new], previous: first.owned, vendorIDs: [])
        XCTAssertEqual(again.owned, first.owned)
        XCTAssertTrue(again.added.isEmpty && again.removed.isEmpty)
        let detached = ProviderConfigStore.definitionModelChanges(instance: p, entries: [original, created],
                                                                  provided: [], previous: again.owned, vendorIDs: [])
        XCTAssertEqual(detached.removed, [created.uuid])
        XCTAssertTrue(detached.owned.isEmpty)
    }

    func testVendorAdoptionCustomizationsAndDifferentUUIDSurviveDetach() throws {
        let p = instance()
        let model = ProviderDefinitionRuntime.BotModel(id: "shared")
        let first = ProviderConfigStore.definitionModelChanges(instance: p, entries: [],
                                                               provided: [model], previous: [:], vendorIDs: [])
        let row = try XCTUnwrap(first.added.first)
        let adopted = ProviderConfigStore.definitionModelChanges(instance: p, entries: [row],
                                                                 provided: [model], previous: first.owned, vendorIDs: [model.id])
        XCTAssertTrue(adopted.owned.isEmpty && adopted.removed.isEmpty && adopted.added.isEmpty)
        var hidden = row
        hidden.isHidden = true
        var custom = row
        custom.isCustom = true
        var edited = row
        edited.userModifiedAt = Date()
        let replacement = ModelEntry(providerInstanceId: p.id, model: row.baseModel)
        for retained in [hidden, custom, edited, replacement] {
            let result = ProviderConfigStore.definitionModelChanges(instance: p, entries: [retained],
                                                                    provided: [], previous: first.owned, vendorIDs: [])
            XCTAssertTrue(result.removed.isEmpty && result.owned.isEmpty)
        }
    }
}
