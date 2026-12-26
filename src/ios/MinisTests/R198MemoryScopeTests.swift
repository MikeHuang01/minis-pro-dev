import Foundation
import XCTest
@testable import Minis

/// Exercise the shipping SQLite store and prompt-selection policy, not copies of them.
final class R198MemoryScopeTests: XCTestCase {
    private let suite = "R198MemoryScopeTests.\(UUID().uuidString)"
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("R198MemoryScopeTests-\(UUID().uuidString)", isDirectory: true)
    private let master = "memory.global.enabled"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testMasterIsAnEffectiveGateNotAReplacementForSessionPreferences() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(MemoryAccessPolicy.isEnabled(sessionEnabled: true, defaults: defaults))
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: false, defaults: defaults))
        let db = root.appendingPathComponent("MinisChat", isDirectory: true)
        let store = ChatStore(baseURL: db)
        let a = await store.createSession(modelId: "model-a")
        let b = await store.createSession(modelId: "model-b")
        await store.setMemoryEnabled(sessionId: a.id, enabled: false)
        let rawA = await store.getMemoryEnabled(sessionId: a.id)
        let rawB = await store.getMemoryEnabled(sessionId: b.id)
        XCTAssertFalse(rawA)
        XCTAssertTrue(rawB)
        defaults.set(false, forKey: master)
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: rawA, defaults: defaults))
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: rawB, defaults: defaults))

        await store.closeDatabase()
        let reopened = ChatStore(baseURL: db)
        let savedA = await reopened.getSession(a.id)
        XCTAssertNotNil(savedA)
        let savedB = await reopened.getSession(b.id)
        XCTAssertNotNil(savedB)
        let persistedA = await reopened.getSessionExtras(a.id)
        let persistedB = await reopened.getSessionExtras(b.id)
        XCTAssertFalse(persistedA.memoryEnabled)
        XCTAssertTrue(persistedB.memoryEnabled)
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: persistedB.memoryEnabled, defaults: reloaded))
        reloaded.set(true, forKey: master)
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: persistedA.memoryEnabled, defaults: reloaded))
        XCTAssertTrue(MemoryAccessPolicy.isEnabled(sessionEnabled: persistedB.memoryEnabled, defaults: reloaded))
    }

    @MainActor
    func testNewSessionsWhileMasterOffKeepRawChoiceIncludingDisabledDraft() async throws {
        // createSession used to read this exact Settings key from .standard.
        // Exercise that regression in the serial MinisTestHost, restoring the prior value.
        let defaults = UserDefaults.standard
        let prior = defaults.object(forKey: master)
        defer {
            if let prior { defaults.set(prior, forKey: master) }
            else { defaults.removeObject(forKey: master) }
        }
        defaults.set(false, forKey: master)
        let store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        let ordinary = await store.createSession(modelId: "ordinary")
        let disabled = await store.createSession(modelId: "draft", memoryEnabled: false)
        let existingDraft = await store.getSession(disabled.id)
        XCTAssertNotNil(existingDraft)
        let existing = await store.getSession(ordinary.id)
        XCTAssertNotNil(existing)
        let a = await store.getMemoryEnabled(sessionId: ordinary.id)
        let b = await store.getMemoryEnabled(sessionId: disabled.id)
        XCTAssertTrue(a)
        XCTAssertFalse(b)
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: a))
        defaults.set(true, forKey: master)
        let missing = await store.getMemoryEnabled(sessionId: UUID().uuidString)
        XCTAssertFalse(missing, "No persisted row must not authorize memory even with the master on")
        XCTAssertTrue(MemoryAccessPolicy.isEnabled(sessionEnabled: a))
        XCTAssertFalse(MemoryAccessPolicy.isEnabled(sessionEnabled: b))
    }

    @MainActor
    func testFileChoicesPersistAndInvalidateOnlyTheirSessionPrompt() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let a = UUID().uuidString, b = UUID().uuidString
        let name = MemoryInjectionPolicy.globalFileName
        let beforeA = MemoryInjectionPolicy.signature(sessionId: a, defaults: defaults)
        let beforeB = MemoryInjectionPolicy.signature(sessionId: b, defaults: defaults)
        MemoryInjectionPolicy.setInjectionEnabled(false, fileName: name, sessionId: a, defaults: defaults)
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(name, sessionId: a, defaults: reloaded))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(name, sessionId: b, defaults: reloaded))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(name, sessionId: nil, defaults: reloaded))
        XCTAssertNotEqual(MemoryInjectionPolicy.signature(sessionId: a, defaults: reloaded), beforeA)
        XCTAssertEqual(MemoryInjectionPolicy.signature(sessionId: b, defaults: reloaded), beforeB)
        reloaded.set(false, forKey: master)
        reloaded.set(true, forKey: master)
        XCTAssertTrue(MemoryInjectionPolicy.disabledFileNames(sessionId: a, defaults: reloaded).contains(name))
        MemoryInjectionPolicy.setInjectionEnabled(true, fileName: name, sessionId: a, defaults: reloaded)
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(name, sessionId: a, defaults: defaults))
    }

    @MainActor
    func testDeviceWideExclusionWinsAndResetRemovesOnlyLocalExclusions() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = MemoryInjectionPolicy.globalFileName
        let daily = "2026-01-15.md"
        defaults.set([file], forKey: "memory.injection.disabledFiles")
        let a = UUID().uuidString, b = UUID().uuidString
        MemoryInjectionPolicy.setInjectionEnabled(true, fileName: file, sessionId: a, defaults: defaults)
        MemoryInjectionPolicy.setInjectionEnabled(true, fileName: file, sessionId: "", defaults: defaults)
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(file, sessionId: a, defaults: defaults))
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(file, sessionId: b, defaults: defaults))
        XCTAssertEqual(defaults.stringArray(forKey: "memory.injection.disabledFiles"), [file])
        for id in [a, b] {
            MemoryInjectionPolicy.setInjectionEnabled(false, fileName: daily, sessionId: id, defaults: defaults)
        }
        MemoryInjectionPolicy.resetSessionOverrides(sessionId: a, defaults: defaults)
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(file, sessionId: a, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(daily, sessionId: a, defaults: defaults))
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(daily, sessionId: b, defaults: defaults))
        MemoryInjectionPolicy.setInjectionEnabled(true, fileName: file, sessionId: nil, defaults: defaults)
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(file, sessionId: a, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(file, sessionId: b, defaults: defaults))
    }

    @MainActor
    func testTwoUnsavedDraftsPromoteOnlyTheChosenScopeIntoSQLiteSession() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let a = "draft:" + UUID().uuidString
        let b = "draft:" + UUID().uuidString
        let global = MemoryInjectionPolicy.globalFileName
        let daily = "2026-01-15.md"
        MemoryInjectionPolicy.setInjectionEnabled(false, fileName: global, sessionId: a, defaults: defaults)
        MemoryInjectionPolicy.setInjectionEnabled(false, fileName: daily, sessionId: b, defaults: defaults)
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(global, sessionId: b, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(daily, sessionId: a, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.disabledFileNames(defaults: defaults).isEmpty)

        let store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        let saved = await store.createSession(modelId: "draft-a", memoryEnabled: false)
        MemoryInjectionPolicy.moveDraftOverrides(from: a, to: saved.id, defaults: defaults)
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: suite))
        let promoted = await store.getSession(saved.id)
        XCTAssertNotNil(promoted)
        let raw = await store.getMemoryEnabled(sessionId: saved.id)
        XCTAssertFalse(raw)
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(global, sessionId: saved.id, defaults: reloaded))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(daily, sessionId: saved.id, defaults: reloaded))
        XCTAssertTrue(MemoryInjectionPolicy.disabledFileNames(sessionId: a, defaults: reloaded).isEmpty)
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(daily, sessionId: b, defaults: reloaded))
        XCTAssertTrue(MemoryInjectionPolicy.disabledFileNames(defaults: reloaded).isEmpty)
    }

    @MainActor
    func testPersonaFileSelectionDoesNotChangeOtherSessionsOrGlobalFile() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let a = UUID().uuidString, b = UUID().uuidString
        let soul = MemoryInjectionPolicy.soulFileName
        MemoryInjectionPolicy.setInjectionEnabled(false, fileName: soul, sessionId: a, defaults: defaults)
        XCTAssertFalse(MemoryInjectionPolicy.isInjectionEnabled(soul, sessionId: a, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(soul, sessionId: b, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.isInjectionEnabled(MemoryInjectionPolicy.globalFileName,
                                                               sessionId: a, defaults: defaults))
        XCTAssertTrue(MemoryInjectionPolicy.disabledFileNames(defaults: defaults).isEmpty)
    }

    @MainActor
    func testDailySelectionReplacesOnlyTheDisabledSessionsNewestFile() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let a = UUID().uuidString, b = UUID().uuidString
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        let now = try XCTUnwrap(format.date(from: "2026-01-15")).addingTimeInterval(12 * 3600)
        let names = ["2026-01-15.md", "2026-01-14.md", "2026-01-13.md", "2026-01-12.md"]
        for name in names {
            try name.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        MemoryInjectionPolicy.setInjectionEnabled(false, fileName: names[0], sessionId: a, defaults: defaults)
        func injected(_ sid: String?) -> [String] {
            MemoryInjectionPolicy.dailyLogCandidates(now: now, directory: root, lookbackDays: 4,
                limit: 3, sessionId: sid, includeExcluded: false, defaults: defaults).map(\.fileName)
        }
        XCTAssertEqual(injected(a), Array(names.dropFirst()))
        XCTAssertEqual(injected(b), Array(names.prefix(3)))
        XCTAssertEqual(injected(nil), Array(names.prefix(3)))
        defaults.set(false, forKey: master)
        XCTAssertTrue(injected(a).isEmpty)
        XCTAssertTrue(injected(b).isEmpty)
        defaults.set(true, forKey: master)
        XCTAssertEqual(injected(a), Array(names.dropFirst()))
        XCTAssertEqual(injected(b), Array(names.prefix(3)))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(names[0]), encoding: .utf8), names[0])
    }
}
