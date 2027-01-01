import XCTest
@testable import Minis

@MainActor
final class R31PickerTests: XCTestCase {
    func testCompactionSourcesPreserveExistingRawValues() {
        for (stored, source) in [
            ("follow", R31CompactionSource.follow),
            ("entry:provider/model:variant", .entry("provider/model:variant")),
            ("group:my-group", .group("my-group")),
        ] {
            XCTAssertEqual(R31CompactionSource(rawValue: stored), source)
            XCTAssertEqual(source.rawValue, stored)
        }
        for invalid in ["", "entry:", "group:", "unknown:id"] {
            XCTAssertNil(R31CompactionSource(rawValue: invalid))
        }
    }

    func testCompactionPickerSelectsDirectAndGroupSourcesWithoutDismissal() {
        let first = ModelEntry(providerInstanceId: "one", model: .claudeHaiku45)
        let second = ModelEntry(providerInstanceId: "two", model: .claudeHaiku45)
        let group = ModelGroup(name: "Fixture group", memberEntryIds: [second.id])
        var source = R31CompactionSource.follow
        let config = R31CompactionSource.pickerConfig(current: source, candidate: { $0.id == second.id },
                                                     select: { source = $0 })
        XCTAssertEqual(config.purpose, .compaction)
        XCTAssertTrue(config.conversationGroupsOnly)
        XCTAssertTrue(config.showsCurrentModelLocator)
        XCTAssertNil(config.currentEntryId?())
        XCTAssertNil(config.currentGroupId?())

        config.chooseEntry(first, toggle: { _ in XCTFail("unexpected toggle") },
                           dismiss: { XCTFail("unexpected dismissal") })
        XCTAssertEqual(source, .follow, "An ineligible entry must not replace the existing setting")
        config.chooseEntry(second, toggle: { _ in XCTFail("unexpected toggle") },
                           dismiss: { XCTFail("Done owns dismissal") })
        XCTAssertEqual(source, .entry(second.id))
        let direct = R31CompactionSource.pickerConfig(current: source, candidate: { _ in true }, select: { source = $0 })
        XCTAssertEqual(direct.currentEntryId?(), second.id)
        XCTAssertNil(direct.currentGroupId?())

        direct.chooseEntry(second, inGroup: group, toggle: { _ in XCTFail("unexpected toggle") },
                           dismiss: { XCTFail("Done owns dismissal") })
        XCTAssertEqual(source, .group(group.id), "Selecting a member keeps the compaction group strategy")
        let grouped = R31CompactionSource.pickerConfig(current: source, candidate: { _ in true }, select: { source = $0 })
        XCTAssertEqual(grouped.currentGroupId?(), group.id)
        XCTAssertNil(grouped.currentEntryId?(), "No chat-model pin is created")
        grouped.onSelectGroup?(ModelGroup(id: "other-group", name: "Other fixture group", memberEntryIds: []))
        XCTAssertEqual(source, .group("other-group"))
    }

    func testRangePercentKeepsCustomSelectionInMenuAndValidatesIntegerInput() {
        XCTAssertEqual(R31CompactionRangePercent.choices(current: 37).filter { $0 == 37 }, [37])
        XCTAssertEqual(R31CompactionRangePercent.choices(current: 50).filter { $0 == 50 }, [50])
        XCTAssertFalse(R31CompactionRangePercent.choices(current: 0).contains(0))
        XCTAssertEqual(R31CompactionRangePercent.normalized(100), 0)
        XCTAssertEqual(R31CompactionRangePercent.edited(" 1 "), 1)
        XCTAssertEqual(R31CompactionRangePercent.edited("99"), 99)
        for invalid in ["", "-1", "0", "100", "50.5", "50%"] {
            XCTAssertNil(R31CompactionRangePercent.edited(invalid))
        }
    }

    func testRangePreviewPreservesLegacyFixedAndAutomaticDefaults() {
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 100_000, waitLine: 85_000, idleLine: nil, tokens: 0), 50_000)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 100_000, waitLine: 85_000, idleLine: nil, tokens: 0, percent: 37), 37_000)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 100_000, waitLine: 85_000, idleLine: nil, tokens: 62_500, percent: 37), 62_500)
        XCTAssertEqual(AutoCompactSetting.rangeLimit(window: 100_000, waitLine: 85_000, idleLine: 70_000, tokens: 0, percent: 99), 69_999)
    }
}
