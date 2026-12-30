import XCTest
@testable import Minis

final class R20ToolsRuntimeTests: XCTestCase {
    func testHistoryMixedArtifactsAreAllOrNothingAndPrivateNeverPersists() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = R20OffloadStore.Source(owner: SessionGenerationStore.shared.current(domain: .persistent, id: UUID().uuidString),
                                            batch: nil, messageID: "same", slot: 1)
        let image = Data([1, 2, 3])
        XCTAssertThrowsError(try R20OffloadStore.storeResult(source: source, directory: root, content: "ok", image: image,
                                                             mime: "image/png", write: { bytes, url in
            try bytes.write(to: url)
            if url.pathExtension == "png" { throw POSIXError(.ENOSPC) }
        }))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        let stored = try R20OffloadStore.storeResult(source: source, directory: root, content: "ok", image: image, mime: "image/png")
        XCTAssertEqual(try stored.map { try Data(contentsOf: $0.url) }, [Data("ok".utf8), image])
        let denied = R20OffloadStore.Source(owner: SessionHandle(domain: .ephemeral, id: UUID().uuidString, generation: 1),
                                            batch: nil, messageID: "same", slot: 1)
        XCTAssertThrowsError(try R20OffloadStore.storeResult(source: denied, directory: root, content: "never", image: nil, mime: nil))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testShellTimingUsesMissingDefaultsAndRejectsExplicitInvalidArguments() throws {
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("{\"delay\":0.25,\"timeout\":1}".utf8)) as? [String: Any])
        let valid = try R20ShellTiming(arguments: args, defaultTimeout: 900)
        XCTAssertEqual(valid.timeout, 1)
        XCTAssertEqual(valid.delayNanoseconds, 250_000_000)
        XCTAssertEqual(try R20ShellTiming(arguments: ["delay": 0], defaultTimeout: 900).delayNanoseconds, 0)
        XCTAssertEqual(try R20ShellTiming(arguments: [:], defaultTimeout: 900).timeout, 900)
        XCTAssertEqual(try R20ShellTiming(arguments: ["timeout": 3_600], defaultTimeout: 900).timeout, 3_600)

        var launches = 0
        func fakeLaunch(arguments: [String: Any]) throws {
            _ = try R20ShellTiming(arguments: arguments, defaultTimeout: 900)
            launches += 1
        }
        let invalid: [Any] = [true, NSNull(), "1", -1, 3601, 1e30, Double.nan, Double.infinity]
        for raw in invalid {
            XCTAssertThrowsError(try fakeLaunch(arguments: ["delay": raw]))
            XCTAssertThrowsError(try fakeLaunch(arguments: ["timeout": raw]))
        }
        XCTAssertThrowsError(try fakeLaunch(arguments: ["timeout": 0]))
        XCTAssertEqual(launches, 0)
        try fakeLaunch(arguments: args)
        XCTAssertEqual(launches, 1)
    }

    func testBatchRequiresEveryResultAtItsOriginalSlotAndBothReservedIDs() throws {
        let handle = SessionHandle(id: "session-A")
        let key = BatchKey(turn: TurnKey(handle: handle, runID: "r"), step: 1)
        let plan = try XCTUnwrap(R20ToolBatchPlan(key: key, toolIDs: ["a", "b"]))
        XCTAssertNil(R20ToolBatchPlan(key: key, toolIDs: ["a", "a"]))
        XCTAssertEqual(plan.ordered([1: "b", 0: "a"], id: { $0 }), ["a", "b"])
        XCTAssertNil(plan.ordered([0: "a"], id: { $0 }))
        XCTAssertNil(plan.ordered([0: "b", 1: "a"], id: { $0 }))
        XCTAssertTrue(plan.accepts(assistantSession: handle.id, assistantID: plan.assistantID, uses: ["a", "b"],
                                  resultSession: handle.id, resultID: plan.resultID, results: ["a", "b"]))
        XCTAssertFalse(plan.accepts(assistantSession: handle.id, assistantID: plan.assistantID, uses: ["a", "b"],
                                   resultSession: "session-B", resultID: plan.resultID, results: ["a", "b"]))
        XCTAssertFalse(plan.accepts(assistantSession: handle.id, assistantID: plan.assistantID, uses: ["a", "b"],
                                   resultSession: handle.id, resultID: plan.assistantID, results: ["a", "b"]))
    }

    func testArtifactsAreIndependentAndFailedWriteLeavesNoReference() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = SessionGenerationStore.shared.current(domain: .persistent, id: UUID().uuidString)
        let source = R20OffloadStore.Source(owner: owner, batch: nil, messageID: "same", slot: 0)
        let store = R20OffloadStore()
        async let first = store.put(source: source, kind: .output, directory: directory, text: "one")
        async let second = store.put(source: source, kind: .output, directory: directory, text: "two")
        let (a, b) = try await (first, second)
        XCTAssertNotEqual(a.url, b.url)
        XCTAssertEqual(try Data(contentsOf: a.url), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: b.url), Data("two".utf8))

        let failed = R20OffloadStore(write: { _, url in
            try Data([0]).write(to: url)
            throw POSIXError(.ENOSPC)
        })
        do {
            _ = try await failed.put(source: source, kind: .input, directory: directory, text: "never published")
            XCTFail("Expected ENOSPC")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ENOSPC)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        _ = SessionGenerationStore.shared.advance(domain: .persistent, id: owner.id)
        do {
            _ = try await store.put(source: source, kind: .output, directory: directory, text: "stale")
            XCTFail("Old generation wrote an artifact")
        } catch R20OffloadStore.Failure.stale {}
    }

    func testFilePreviewBoundsUTF8AndCRLF() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let body = "a\r\n🙂xyz\r\n" + String(repeating: "大", count: 100_000)
        try Data(body.utf8).write(to: file)
        let lineLimited = try R20FilePreview.read(file, maxBytes: 100, maxLines: 2)
        XCTAssertEqual(lineLimited.text, "a\r\n🙂xyz\r\n")
        XCTAssertTrue(lineLimited.truncated)
        XCTAssertEqual(try R20FilePreview.read(file, maxBytes: 5).text, "a\r\n")
        XCTAssertEqual(R20FilePreview.firstLine(body), "a")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), body)
    }
}
