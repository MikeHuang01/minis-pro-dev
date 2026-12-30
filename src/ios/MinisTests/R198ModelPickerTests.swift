import XCTest
@testable import Minis

/// Exercises the same dispatch and binding construction used by the picker,
/// without a configured account, network access, or writes to the user's store.
@MainActor
final class R198ModelPickerTests: XCTestCase {
    func testGroupCoolingIsScopedAndRecoversWithoutTimer() {
        var health = GroupRouteHealth()
        health.failed("a", "m", now: 10)
        XCTAssertFalse(health.cooling("a", "m", now: 11))
        health.failed("a", "m", now: 20)
        XCTAssertTrue(health.cooling("a", "m", now: 79))
        XCTAssertFalse(health.cooling("b", "m", now: 79))
        XCTAssertFalse(health.cooling("a", "m", now: 80))
        XCTAssertTrue(health.recovered("a", "m", now: 80))
        health.succeeded("a", "m")
        XCTAssertFalse(health.recovered("a", "m", now: 81))
        health.failed("a", "m", now: 82)
        health.failed("a", "m", now: 400)
        XCTAssertFalse(health.cooling("a", "m", now: 401))
    }

    private func entry(_ provider: String) -> ModelEntry {
        ModelEntry(providerInstanceId: provider, model: .claudeHaiku45)
    }

    func testLocatorPrefersGroupAndNeverTargetsAnotherProvidersCopy() {
        let a = entry("first"), b = entry("second")
        func target(_ group: String?, _ id: String?) -> ModelPickerLocation? {
            ModelPickerLocation.resolve(group: group, entry: id,
                                        hasGroup: { $0 == "bound" }, hasEntry: { $0 == b.id })
        }
        XCTAssertEqual(target("bound", b.id), .group("bound"))
        XCTAssertEqual(target("bound", nil), .group("bound"))
        XCTAssertNil(target("deleted", b.id))
        XCTAssertEqual(target(nil, b.id), .entry(b.id))
        XCTAssertNil(target(nil, a.id))
        XCTAssertNil(target(nil, nil))
        XCTAssertFalse(ModelPickerConfig().showsCurrentModelLocator)
        XCTAssertFalse(ModelPickerConfig(mode: .multi).showsCurrentModelLocator)
    }

    func testSameModelOnDifferentProvidersSurvivesRoundTrip() throws {
        let first = entry("first"), second = entry("second")
        let sub = SessionModelSource.directEntry(modelEntryId: first.id)
        let previous = SessionModelBinding(sessionId: "draft", primarySource: .group(groupId: "main", resolvedEntryId: first.id), subModelSource: sub)
        let next = SessionModelBinder.entryBinding(second, groupID: nil, sessionID: "draft", existing: previous)
        let restored = try JSONDecoder().decode(SessionModelBinding.self, from: JSONEncoder().encode(next))
        XCTAssertEqual(restored.sessionId, "draft")
        XCTAssertEqual(restored.subModelSource, sub)
        XCTAssertEqual(restored.primarySource.preferredReference, second.id)
        XCTAssertNotEqual(restored.primarySource.preferredReference, first.id)
        XCTAssertEqual([first, second].first { $0.id == restored.primarySource.preferredReference }?.providerInstanceId, "second")
        let pinned = SessionModelBinder.entryBinding(second, groupID: "other", sessionID: "draft", existing: restored)
        XCTAssertEqual(pinned.primarySource, .group(groupId: "other", resolvedEntryId: second.id))
        XCTAssertEqual(pinned.subModelSource, sub)
    }

    func testGroupMemberUsesExactlyOneScopedCallback() {
        let target = entry("second")
        let group = ModelGroup(name: "group", memberEntryIds: [target.id])
        var selected: [String] = []
        let picker = ModelPickerConfig(dismissOnSelect: false,
                                       onSelect: { _ in XCTFail("lost group") },
                                       onSelectGroup: { _ in XCTFail("lost explicit member") },
                                       onSelectInGroup: { selected.append($1.id + ":" + $0.id) })
        picker.chooseEntry(target, inGroup: group, toggle: { _ in XCTFail("unexpected multi") },
                           dismiss: { XCTFail("premature dismissal") })
        XCTAssertEqual(selected, [group.id + ":" + target.id])
    }

    func testSelectionDispatchHonorsModeAndConfirmationOwner() {
        let target = entry("second")
        var calls: [String] = []
        var picker = ModelPickerConfig(dismissOnSelect: false, onSelect: { calls.append($0.id) })
        @MainActor func tap() {
            picker.chooseEntry(target, toggle: { calls.append("toggle:" + $0) }, dismiss: { calls.append("dismiss") })
        }
        tap()
        XCTAssertEqual(calls, [target.id], "The session handles its own confirmation and dismissal")
        calls.removeAll()
        picker.dismissOnSelect = true
        tap()
        XCTAssertEqual(calls, [target.id, "dismiss"])
        calls.removeAll()
        picker.mode = .multi
        tap()
        XCTAssertEqual(calls, ["toggle:" + target.id])
        calls.removeAll()
        picker.isDisabled = { _ in true }
        tap()
        XCTAssertTrue(calls.isEmpty)
    }
}
