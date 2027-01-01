import Foundation
import XCTest
@testable import Minis

final class R25BridgeTests: XCTestCase {
    private func route(_ rpc: R25Bridge.RPC = .chat, buddy: Bool = false) -> R25Bridge.Route {
        let url = R25Bridge.endpoint(base: "https://provider.example", appendV1: true, rpc: rpc)!
        return .init(publicID: "instance/vendor/model", upstreamModel: "vendor/model", rpc: rpc,
                     target: buddy ? .buddy("fixture") : .key(url, instanceID: "instance"))
    }

    func testSharedModelsGroupExactIDsWithoutGrantingOtherSources() throws {
        func row(_ owner: String, _ id: String, _ name: String) -> ModelEntry {
            ModelEntry(providerInstanceId: owner, model: LLMModel(id: id, displayName: name, provider: "OpenAI"))
        }
        let first = row("a", "vendor/demo", "Sample")
        let second = row("b", "vendor/demo", "Alias")
        let other = row("c", "other/demo", "Sample")
        let groups = R27SharedModelGroup.make([first, second, other])
        XCTAssertEqual(groups.count, 2)
        let group = try XCTUnwrap(groups.first { $0.id == "vendor/demo" })
        XCTAssertEqual(group.sources.map { $0.id }, [first.id, second.id])
        XCTAssertEqual(group.sharedCount(in: []), 0)
        XCTAssertEqual(group.sharedCount(in: [other.id, first.id]), 1)
        XCTAssertEqual(group.sharedCount(in: [first.id, second.id]), 2)
    }

    func testRegionalAccountIsOptInAndNeverCrossesRegions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(R26GatewayGrants.selected(.cn, defaults: defaults))
        R26GatewayGrants.set("fixture-cn", region: .cn, defaults: defaults)
        XCTAssertNil(R26GatewayGrants.selected(.global, defaults: defaults))
        R26GatewayGrants.set("fixture-global", region: .global, defaults: defaults)
        R26GatewayGrants.revoke("fixture-cn", defaults: defaults)
        XCTAssertNil(R26GatewayGrants.selected(.cn, defaults: defaults))
        XCTAssertEqual(R26GatewayGrants.selected(.global, defaults: defaults), "fixture-global")
    }

    func testEmptyAllowlistDeniesListingAndInference() throws {
        let model = route()
        let body = try JSONSerialization.data(withJSONObject: ["model": model.publicID])
        XCTAssertEqual(R25Bridge.publishedIDs([model], allowed: []), [])
        XCTAssertEqual(R25Bridge.publishedIDs([model, model], allowed: [model.publicID]), [model.publicID])
        XCTAssertThrowsError(try R25Bridge.prepare(body: body, rpc: .chat, routes: [model], allowed: [])) {
            XCTAssertEqual(($0 as? R25Bridge.Failure)?.report.0, 404)
        }
        let bareModel = try JSONSerialization.data(withJSONObject: ["model": model.upstreamModel])
        XCTAssertThrowsError(try R25Bridge.prepare(body: bareModel, rpc: .chat, routes: [model], allowed: [model.publicID]))
    }

    func testClientRoutingAndHeaderFieldsAreRejected() throws {
        let model = route()
        for field in ["base_url", "url", "headers", "api_key", "authorization", "provider", "local_tools"] {
            let body = try JSONSerialization.data(withJSONObject: ["model": model.publicID, field: "fixture"])
            XCTAssertThrowsError(try R25Bridge.prepare(body: body, rpc: .chat, routes: [model], allowed: [model.publicID]))
        }
        let responses = route(.responses)
        let remote: [String: Any] = ["model": responses.publicID, "tools": [["type": "mcp", "server_url": "https://example.test"]]]
        XCTAssertThrowsError(try R25Bridge.prepare(body: JSONSerialization.data(withJSONObject: remote),
                                                    rpc: .responses, routes: [responses], allowed: [responses.publicID]))
        let declaration: [String: Any] = ["model": responses.publicID, "tools": [["type": "function", "name": "client_function"]]]
        XCTAssertNoThrow(try R25Bridge.prepare(body: JSONSerialization.data(withJSONObject: declaration),
                                               rpc: .responses, routes: [responses], allowed: [responses.publicID]))
    }

    func testNativeProtocolsAndStrictWorkBuddyStreaming() throws {
        for rpc in [R25Bridge.RPC.responses, .messages] {
            let model = route(rpc)
            var payload: [String: Any] = ["model": model.publicID]
            if rpc == .messages { payload["max_tokens"] = 10 }
            let body = try JSONSerialization.data(withJSONObject: payload)
            let (_, outbound, stream) = try R25Bridge.prepare(body: body, rpc: rpc, routes: [model], allowed: [model.publicID])
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: outbound) as? [String: Any])
            XCTAssertEqual(json["model"] as? String, model.upstreamModel)
            XCTAssertFalse(stream)
            XCTAssertThrowsError(try R25Bridge.prepare(body: body, rpc: .chat, routes: [model], allowed: [model.publicID]))
        }
        let model = route(buddy: true)
        let invalidValues: [Any] = [false, 1, "true", NSNull()]
        for invalid in invalidValues {
            let body = try JSONSerialization.data(withJSONObject: ["model": model.publicID, "stream": invalid])
            XCTAssertThrowsError(try R25Bridge.prepare(body: body, rpc: .chat, routes: [model], allowed: [model.publicID]))
        }
        let body = try JSONSerialization.data(withJSONObject: ["model": model.publicID, "stream": true])
        XCTAssertTrue(try R25Bridge.prepare(body: body, rpc: .chat, routes: [model], allowed: [model.publicID]).2)
    }

    func testFixedHTTPSRoutesAndAuthenticationHeaders() throws {
        for base in ["http://provider.example", "https://127.0.0.1", "https://[::1]", "https://device.local",
                     "https://user@provider.example", "https://provider.example?target=x", "https://provider.example#target"] {
            XCTAssertNil(R25Bridge.endpoint(base: base, appendV1: true, rpc: .chat))
        }
        let chat = R25Bridge.endpoint(base: "https://provider.example/api/v1/", appendV1: true, rpc: .chat)
        XCTAssertEqual(chat?.absoluteString, "https://provider.example/api/v1/chat/completions")
        let full = R25Bridge.endpoint(base: "https://provider.example/api/v2/responses", appendV1: false, rpc: .responses)
        XCTAssertEqual(full?.absoluteString, "https://provider.example/api/v2/responses")
        for rpc in [R25Bridge.RPC.chat, .messages, .responses] {
            let model = route(rpc)
            let request = try R25Bridge.apiRequest(route: model, key: "fixture-key", body: Data(), stream: true)
            XCTAssertEqual(request.url?.path, rpc.rawValue)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), rpc == .messages ? nil : "Bearer fixture-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), rpc == .messages ? "fixture-key" : nil)
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), rpc == .messages ? "2023-06-01" : nil)
        }
        let configuration = R25Bridge.sessionConfiguration()
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
    }

    func testRedirectDelegateRefusesSecondRequest() throws {
        let session = URLSession(configuration: R25Bridge.sessionConfiguration())
        defer { session.invalidateAndCancel() }
        let original = try XCTUnwrap(URL(string: "https://provider.example/v1/responses"))
        let alternate = try XCTUnwrap(URL(string: "https://alternate.example"))
        let response = try XCTUnwrap(HTTPURLResponse(url: original, statusCode: 307, httpVersion: nil,
                                                     headerFields: ["Location": alternate.absoluteString]))
        // Unresumed task: this exercises the refusal without any network access.
        let task = session.dataTask(with: original)
        let rejected = expectation(description: "Redirect refused")
        R25NoRedirect().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                  newRequest: URLRequest(url: alternate)) { request in
            XCTAssertNil(request)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 1)
    }

    func testSSEPassesValidEventsAndBlocksRawErrors() async throws {
        let good = Data("data: [DONE]".utf8) + Data([10, 10])
        let bad = try JSONSerialization.data(withJSONObject: ["error": ["message": "SECRET-FIXTURE"]])
        let frame = Data("data: ".utf8) + bad + Data([13, 13])
        var forwarded: [Data] = []
        do {
            try await R25Bridge.relay(FixtureBytes(data: good + frame)) { forwarded.append($0) }
            XCTFail("Expected upstream error")
        } catch {
            XCTAssertEqual((error as? R25Bridge.Failure)?.report.0, 502)
        }
        XCTAssertEqual(forwarded, [good])
        XCTAssertTrue(R25Bridge.isErrorEvent(Data("event: response.failed".utf8) + Data([10, 10])))
        let synthetic = try R25Bridge.errorEvent(rpc: .responses, code: "upstream_request_failed")
        let text = String(decoding: synthetic, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("event: error"))
        XCTAssertFalse(text.contains("SECRET-FIXTURE"))
        XCTAssertFalse(text.contains("[DONE]"))
    }

    func testSSERelayStopsPullingWhenDownstreamCloses() async throws {
        final class Counter { var pulls = 0 }
        let counter = Counter()
        let first = Data(": heartbeat".utf8) + Data([13, 10, 13, 10])
        do {
            try await R25Bridge.relay(FixtureBytes(data: first + first, onPull: { counter.pulls += 1 })) { _ in
                XCTAssertLessThanOrEqual(counter.pulls, first.count)
                throw CancellationError()
            }
            XCTFail("Expected downstream cancellation")
        } catch is CancellationError {
            XCTAssertLessThanOrEqual(counter.pulls, first.count)
        }
    }
}

private struct FixtureBytes: AsyncSequence {
    typealias Element = UInt8
    var data: Data
    var onPull: () -> Void = {}

    struct AsyncIterator: AsyncIteratorProtocol {
        var bytes: Data.Iterator
        var onPull: () -> Void
        mutating func next() async -> UInt8? {
            onPull()
            return bytes.next()
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        .init(bytes: data.makeIterator(), onPull: onPull)
    }
}
