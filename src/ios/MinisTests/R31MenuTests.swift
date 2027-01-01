import XCTest
@testable import Minis

final class R31MenuTests: XCTestCase {
    func testSoulMenuNamesCurrentOptionAndPreservesLegacyBehavior() {
        var library = SoulPersonalityLibrary()
        let available = SoulPersonalityLibrary.Document(name: "Guide.md", body: "", enabled: true)
        let disabled = SoulPersonalityLibrary.Document(name: "Hidden.md", body: "", enabled: false)
        library.additional = [available, disabled]
        func snapshot(_ requested: String?, _ owner: SessionHandle, canChange: Bool = true) -> R31SoulMenu {
            R31SoulMenu(owner: owner, generation: 1, scope: owner.id, requested: requested,
                        fallback: available.selectionID, primaryName: "Minis", library: library, canChange: canChange)
        }
        let draft = SessionHandle(id: "draft:test")
        let existing = SessionHandle(id: "existing")
        let chosen = snapshot(available.selectionID, draft)
        XCTAssertTrue(chosen.title.contains("Guide"))
        XCTAssertEqual(chosen.options.map { $0.id },
                       [SoulPersonalityLibrary.primary, available.selectionID, SoulPersonalityLibrary.legacySelectionID])
        XCTAssertEqual(snapshot(disabled.selectionID, draft).selected.id, available.selectionID)
        XCTAssertEqual(snapshot(nil, existing).selected.id, SoulPersonalityLibrary.legacySelectionID)
        XCTAssertFalse(snapshot(available.selectionID, existing, canChange: false).canChange)
        XCTAssertNotEqual(chosen, snapshot(available.selectionID, existing))
    }

    func testOrdinaryCallRemainsVisibleButDisabledWhileComposerIsBusy() {
        let draft = SessionHandle(id: "draft:test")
        XCTAssertEqual(R31CallMenuState(owner: draft, hasDraft: false, editing: false, recording: false), .enabled(draft))
        XCTAssertEqual(R31CallMenuState(owner: draft, hasDraft: true, editing: false, recording: false), .disabled)
        XCTAssertEqual(R31CallMenuState(owner: draft, hasDraft: false, editing: true, recording: false), .disabled)
        XCTAssertEqual(R31CallMenuState(owner: draft, hasDraft: false, editing: false, recording: true), .disabled)
    }

    func testIneligibleChatsNeverShowCall() {
        XCTAssertEqual(R31CallMenuState(owner: nil, hasDraft: false, editing: false, recording: false), .hidden)
        XCTAssertEqual(R31CallMenuState(owner: nil, hasDraft: true, editing: true, recording: true), .hidden)
    }

    func testCallPresentationKeepsOriginalOwnerAndGeneration() {
        let original = SessionHandle(id: "draft:test", generation: 1)
        let replacement = SessionHandle(id: original.id, generation: 2)
        let call = R31CallPresentation(owner: original)
        XCTAssertEqual(call.id, original)
        XCTAssertNotEqual(call.id, replacement)
    }
}
