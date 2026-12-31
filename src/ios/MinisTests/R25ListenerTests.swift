import Foundation
import Network
import XCTest
@testable import Minis

final class R25ListenerTests: XCTestCase {
    private let key = String(repeating: "a", count: 43)
    private let hosts: Set<String> = ["127.0.0.1:8765", "localhost:8765"]

    private func request(_ line: String, _ headers: [String]) throws -> R25HTTP.Request {
        try R25HTTP.parse(Data(([line] + headers).joined(separator: "\r\n").utf8),
                          secret: Array(key.utf8), authorities: hosts)
    }

    private var requiredHeaders: [String] { ["Host: 127.0.0.1:8765", "Authorization: Bearer \(key)"] }

    private func rejects(_ status: Int, _ line: String, _ headers: [String], file: StaticString = #filePath, lineNumber: UInt = #line) {
        XCTAssertThrowsError(try request(line, headers), file: file, line: lineNumber) {
            XCTAssertEqual(($0 as? R25HTTP.Rejection)?.status, status, file: file, line: lineNumber)
        }
    }

    func testAllowedRoutesAndBothAuthenticationForms() throws {
        XCTAssertEqual(try request("GET /v1/models HTTP/1.1", requiredHeaders).length, 0)
        for path in ["/v1/chat/completions", "/v1/messages", "/v1/responses"] {
            let parsed = try request("POST \(path) HTTP/1.1", ["Host: localhost:8765", "x-api-key: \(key)", "Content-Length: 2"])
            XCTAssertEqual(parsed.path, path)
            XCTAssertEqual(parsed.length, 2)
        }
    }

    func testMissingWrongOrAmbiguousAuthenticationFails() {
        let line = "GET /v1/models HTTP/1.1"
        let host = ["Host: 127.0.0.1:8765"]
        rejects(401, line, host)
        rejects(401, line, host + ["Authorization: Bearer \(key.dropLast())b"])
        rejects(401, line, host + ["Authorization: Basic \(key)"])
        rejects(401, line, requiredHeaders + ["x-api-key: \(key)"])
        rejects(400, line, requiredHeaders + ["authorization: Bearer \(key)"])
        XCTAssertFalse(R25HTTP.validSecret(Array("short".utf8)))
        XCTAssertFalse(R25HTTP.validSecret(Array((key + "=").utf8)))
        XCTAssertTrue(R25HTTP.validSecret(Array(key.utf8)))
    }

    func testExactMethodsPathsAndAuthority() {
        for path in ["/v1/models/", "/v1/models?x=1", "/v1/%6dodels", "http://127.0.0.1:8765/v1/models", "/v1/Models"] {
            rejects(404, "GET \(path) HTTP/1.1", requiredHeaders)
        }
        rejects(405, "HEAD /v1/models HTTP/1.1", requiredHeaders)
        rejects(405, "POST /v1/models HTTP/1.1", requiredHeaders)
        rejects(405, "GET /v1/messages HTTP/1.1", requiredHeaders)
        rejects(400, "GET /v1/models HTTP/1.0", requiredHeaders)
        rejects(400, "GET /v1/models HTTP/1.1", ["Host: unrelated.example:8765", requiredHeaders[1]])
    }

    func testRequestFramingAndSizeBounds() throws {
        let line = "POST /v1/messages HTTP/1.1"
        rejects(411, line, requiredHeaders)
        rejects(400, line, requiredHeaders + ["Content-Length: 1", "content-length: 1"])
        rejects(400, line, requiredHeaders + ["Content-Length: 1, 1"])
        rejects(400, line, requiredHeaders + ["Content-Length: -1"])
        rejects(400, line, requiredHeaders + ["Transfer-Encoding: chunked", "Content-Length: 1"])
        rejects(417, line, requiredHeaders + ["Expect: 100-continue", "Content-Length: 1"])
        rejects(413, line, requiredHeaders + ["Content-Length: \(R25HTTP.bodyLimit + 1)"])
        rejects(413, line, requiredHeaders + ["Content-Length: 999999999999999999999999"])
        rejects(431, line, requiredHeaders + ["X-Large: " + String(repeating: "a", count: R25HTTP.headerLimit)])
        XCTAssertEqual(try request(line, requiredHeaders + ["Content-Length: \(R25HTTP.bodyLimit)"]).length, R25HTTP.bodyLimit)
    }

    func testAddressAndRateLimits() {
        let binding = R25ListenerBinding.loopback
        XCTAssertTrue(binding.admits(.hostPort(host: .ipv4(.loopback), port: 12345)))
        XCTAssertFalse(binding.admits(.hostPort(host: .ipv6(.loopback), port: 12345)))
        XCTAssertTrue(binding.admits(.hostPort(host: .name("127.0.0.1", nil), port: 12345)))
        XCTAssertTrue(binding.admits(.hostPort(host: "::ffff:127.0.0.1", port: 12345)))
        XCTAssertFalse(binding.admits(.hostPort(host: "::ffff:192.168.1.2", port: 12345)))
        XCTAssertFalse(binding.admits(.hostPort(host: .name("localhost", nil), port: 12345)))
        XCTAssertFalse(binding.admits(.hostPort(host: "192.168.1.2", port: 12345)))
        let allowed: [UInt32] = [0x0A000001, 0xAC100001, 0xAC1F0001, 0xC0A80101]
        let denied: [UInt32] = [0x7F000001, 0xA9FE0101, 0xAC0F0001, 0xAC200001, 0x08080808]
        for ip in allowed { XCTAssertTrue(R25ListenerBinding.privateIPv4(ip)) }
        for ip in denied { XCTAssertFalse(R25ListenerBinding.privateIPv4(ip)) }
        XCTAssertTrue(R25ListenerBinding.admitsLANPeer(0xC0A80102, address: 0xC0A80101, mask: 0xFFFFFF00))
        XCTAssertFalse(R25ListenerBinding.admitsLANPeer(0xC0A80202, address: 0xC0A80101, mask: 0xFFFFFF00))
        var limiter = R25ListenerRateLimit(capacity: 2, perSecond: 4, now: 100)
        XCTAssertTrue(limiter.take(now: 100))
        XCTAssertTrue(limiter.take(now: 100))
        XCTAssertFalse(limiter.take(now: 100.125))
        XCTAssertFalse(limiter.take(now: 99))
        XCTAssertTrue(limiter.take(now: 100.25))
        XCTAssertFalse(limiter.take(now: 100.25))
    }

    func testChunkAndBodylessRejectionFraming() {
        XCTAssertEqual(R25HTTP.chunk(Data([0, 255])), Data([50, 13, 10, 0, 255, 13, 10]))
        let wire = String(decoding: R25HTTP.empty(429, extra: "Retry-After: 1\r\n"), as: UTF8.self)
        XCTAssertTrue(wire.hasPrefix("HTTP/1.1 429 Too Many Requests\r\n"))
        XCTAssertTrue(wire.hasSuffix("Content-Length: 0\r\nRetry-After: 1\r\n\r\n"))
    }

    @MainActor
    func testInvalidStartArgumentsAndRepeatedStop() {
        let listener = R25Listener()
        XCTAssertThrowsError(try listener.start(port: 0, lan: false, secret: key) { _, _, _ in })
        XCTAssertThrowsError(try listener.start(port: 8765, lan: false, secret: "weak") { _, _, _ in })
        listener.stop()
        listener.stop()
    }

    @MainActor
    func testLoopbackStreamsAndStopCancelsHandler() async throws {
        let listener = R25Listener()
        defer { listener.stop() }
        let ready = expectation(description: "listener reports ready")
        let started = XCTestExpectation(description: "request handler entered")
        let cancelled = XCTestExpectation(description: "request handler cancelled by stop")
        let port = UInt16.random(in: 49152...65535)
        listener.onReady = { ready.fulfill() }
        listener.onFailure = { XCTFail($0) }
        try listener.start(port: port, lan: false, secret: key) { path, body, writer in
            do {
                if path == "/v1/models" {
                    try await writer.start(status: 200, contentType: "text/plain")
                    try await writer.write(Data("one".utf8))
                    try await writer.write(Data("two".utf8))
                } else {
                    XCTAssertEqual(path, "/v1/messages")
                    XCTAssertEqual(body, Data("{}".utf8))
                    started.fulfill()
                    do {
                        try await Task.sleep(nanoseconds: 15_000_000_000)
                        XCTFail("expected cancellation")
                    } catch is CancellationError {
                        XCTAssertTrue(Task.isCancelled)
                        cancelled.fulfill()
                    }
                }
            } catch { XCTFail("unexpected writer error: \(error)") }
        }
        await fulfillment(of: [ready], timeout: 3)
        guard listener.isReady else { XCTFail("loopback listener did not become ready"); return }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var get = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/models")))
        get.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await session.data(for: get)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(body, Data("onetwo".utf8))

        var post = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/messages")))
        post.httpMethod = "POST"
        post.setValue(key, forHTTPHeaderField: "x-api-key")
        post.httpBody = Data("{}".utf8)
        let pending = Task { try await session.data(for: post) }
        defer { pending.cancel() }
        await fulfillment(of: [started], timeout: 3)
        listener.stop()
        await fulfillment(of: [cancelled], timeout: 3)
        _ = try? await pending.value
        XCTAssertFalse(listener.isReady)
    }
}
