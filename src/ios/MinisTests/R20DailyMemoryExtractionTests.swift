import Foundation
import XCTest
@testable import Minis

final class R20DailyMemoryExtractionTests: XCTestCase {
    private struct FakeTransport: R20DailyMemoryModelTransport {
        let response: String
        func extractDailyMemory(prompt: String) async throws -> String { response }
    }

    func testTransportResponseCommitsThroughRepository() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("2026-12-30.md")
        let transport = FakeTransport(response: #"{"entries":[{"timestamp":"2026-12-30 09:00:00","content":"prefers concise answers\n"}]}"#)
        let changed = try await R20DailyMemoryExtraction.extractAndCommit(
            dateKey: "2026-12-30", transcript: "User prefers concise answers.",
            transport: transport, destination: destination, canUseMemory: { true })
        XCTAssertTrue(changed)
        XCTAssertTrue(try String(contentsOf: destination).contains("prefers concise answers"))
    }

    func testDisabledPolicyNeverCallsTransportOrWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("2026-12-30.md")
        let transport = FakeTransport(response: #"{"entries":[{"timestamp":"","content":"must not write"}]}"#)
        do {
            _ = try await R20DailyMemoryExtraction.extractAndCommit(
                dateKey: "2026-12-30", transcript: "secret", transport: transport,
                destination: destination, canUseMemory: { false })
            XCTFail("expected disabled")
        } catch R20DailyMemoryExtraction.Error.disabled {
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testPolicyChangeAfterTransportPreventsCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("2026-12-30.md")
        let transport = FakeTransport(response: #"{"entries":[{"timestamp":"","content":"stale"}]}"#)
        var allowed = true
        do {
            _ = try await R20DailyMemoryExtraction.extractAndCommit(
                dateKey: "2026-12-30", transcript: "text", transport: transport,
                destination: destination, canUseMemory: {
                    defer { allowed = false }
                    return allowed
                })
            XCTFail("expected stale policy")
        } catch R20DailyMemoryExtraction.Error.stalePolicy {
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }
}
