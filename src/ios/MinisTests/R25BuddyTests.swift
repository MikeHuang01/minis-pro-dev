import Foundation
import XCTest
@testable import Minis

final class R25BuddyTests: XCTestCase {
    private func fixture(_ region: R25Region, key: Bool = true) -> R25Account {
        R25Account(region: region, uid: "test-user", label: "Fixture", accessToken: "fixture-value-not-a-key",
                   refreshToken: nil, expiresAt: nil, isAPIKey: key)
    }

    func testInteractiveLoginIsRegionAndAttemptBound() throws {
        let nonce = UUID().uuidString
        let cn = try R29BuddySignIn.browserURL(nil, region: .cn, state: nonce)
        let global = try R29BuddySignIn.browserURL(nil, region: .global, state: nonce)
        XCTAssertEqual(cn.host, "www.codebuddy.cn")
        XCTAssertEqual(global.host, "www.workbuddy.ai")
        XCTAssertThrowsError(try R29BuddySignIn.browserURL(cn.absoluteString, region: .global, state: nonce))
        XCTAssertThrowsError(try R29BuddySignIn.browserURL(global.absoluteString, region: .global, state: UUID().uuidString))
        XCTAssertThrowsError(try R29BuddySignIn.browserURL(cn.absoluteString + "&state=second", region: .cn, state: nonce))
        XCTAssertThrowsError(try R29BuddySignIn.browserURL("https://invalid.example/login", region: .cn, state: nonce))
    }

    func testFreeTestModelRequiresExplicitZero() {
        XCTAssertTrue(R25Buddy.isReportedFree("x0.00"))
        XCTAssertTrue(R25Buddy.isReportedFree("×0"))
        XCTAssertFalse(R25Buddy.isReportedFree("model:free"))
        XCTAssertFalse(R25Buddy.isReportedFree("x0.01"))
        XCTAssertFalse(R25Buddy.isReportedFree("—"))
    }

    func testFreePriceNeverComesFromAnAlias() throws {
        let data = Data(#"{"models":[{"id":"a","name":"alias · x0.00"},{"id":"b","credits":"x0.00"},{"id":"c","credits":false}]}"#.utf8)
        let models = try R25Buddy.decodeCatalog(data)
        XCTAssertEqual(models.count, 3)
        XCTAssertEqual(models.filter { $0.subscriptionZeroRate == true }.map { $0.id }, ["b"])
    }

    func testIsolation() throws {
        let cn = fixture(.cn), global = fixture(.global)
        XCTAssertNotEqual(R25Buddy.instanceID(cn), R25Buddy.instanceID(global))
        XCTAssertEqual(R25Buddy.accountID(R25Buddy.instanceID(global)), global.id)
        XCTAssertNil(R25Buddy.accountID("ordinary"))
        XCTAssertNil(R25Buddy.accountID("r25-workbuddy-"))
        let request = try R25Buddy.authorized(cn, path: "/v2/chat/completions")
        XCTAssertEqual(request.url?.host, "copilot.tencent.com")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertThrowsError(try R25Buddy.authorized(cn, path: "https://example.org/"))
        XCTAssertThrowsError(try R25Buddy.authorized(global, path: "//copilot.tencent.com/path"))
        var oauth = fixture(.global, key: false)
        oauth.transferDomain = "workbuddy.cn"
        XCTAssertThrowsError(try R25Buddy.authorized(oauth, path: "/v3/config"))
        oauth.transferDomain = "workbuddy.ai"
        oauth.expiresAt = .distantPast
        XCTAssertThrowsError(try R25Buddy.authorized(oauth, path: "/v3/config"))
    }

    func testModelCapabilities() {
        let row: [String: Any] = ["id": "m", "maxInputTokens": 320000, "supportsImages": true,
                                  "reasoning": ["supportedEfforts": ["high"]]]
        let models = R25Buddy.parseModels(["agents": [["name": "cli", "models": ["m"]]],
                                          "models": [row, row, ["id": "other"]]])
        XCTAssertEqual(models.map { $0.id }, ["m"])
        XCTAssertEqual(models.first?.contextWindow, 320000)
        XCTAssertEqual(models.first?.reasoningEffortValues, ["high"])
        XCTAssertTrue(models.first?.modalityOverride?.contains(.imageInput) == true)
    }

    func testCatalogEnvelopePreservesAllowlistAndFirstValidRecord() throws {
        let json = #"{"data":{"agents":[{"name":"cli","models":["m","other"]}],"Response":{"agents":[{"name":"cli","models":["m"]}],"models":[null,{"id":"bad\nvalue"},{"id":"other"},{"id":"m","name":"Name","maxInputTokens":"320000","maxOutputTokens":4096,"reasoning":{"effort":"high"}},{"id":"m","name":"Duplicate"}]}}}"#
        let models = try R25Buddy.decodeCatalog(Data(json.utf8))
        XCTAssertEqual(models.map { $0.id }, ["m"])
        XCTAssertEqual(models.first?.displayName, "Name")
        XCTAssertEqual(models.first?.contextWindow, 320_000)
        XCTAssertEqual(models.first?.maxOutputTokens, 4096)
        XCTAssertEqual(models.first?.reasoningEffortValues, ["high"])
        XCTAssertEqual(models.first?.limitsReportedByEndpoint, true)
    }

    func testCatalogAcceptsArrayAndListAndDoesNotInventCapabilities() throws {
        let row = #"{"id":"m","name":"Private\nLabel","maxInputTokens":true,"maxOutputTokens":4096,"supportsImages":1}"#
        for json in ["[" + row + "]", #"{"object":"list","data":["# + row + "]}"] {
            let model = try XCTUnwrap(R25Buddy.decodeCatalog(Data(json.utf8)).first)
            XCTAssertEqual(model.id, "m")
            XCTAssertEqual(model.displayName, "m")
            XCTAssertNil(model.contextWindow)
            XCTAssertEqual(model.maxOutputTokens, 4096)
            XCTAssertEqual(model.limitsReportedByEndpoint, true)
            XCTAssertFalse(model.modalityOverride?.contains(.imageInput) == true)
        }
    }

    func testDirectoryMakesOneReadOnlyNativeRequestToEachRegion() async throws {
        let regions: [(R25Region, String)] = [(.cn, "copilot.tencent.com"), (.global, "www.workbuddy.ai")]
        for (region, host) in regions {
            var count = 0
            let models = try await R25Buddy.catalog(fixture(region)) { request in
                count += 1
                XCTAssertEqual(request.url?.absoluteString, "https://" + host + "/v3/config")
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
                XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
                XCTAssertNil(request.httpBody)
                XCTAssertFalse(request.httpShouldHandleCookies)
                return (200, Data(#"{"models":[{"id":"fixture-model"}]}"#.utf8))
            }
            XCTAssertEqual(count, 1)
            XCTAssertEqual(models.map { $0.id }, ["fixture-model"])
        }
    }

    func testCNDirectoryFallbackIsOnceAndSameOrigin() async throws {
        for status in [404, 200] {
            var paths = [String]()
            let models = try await R25Buddy.catalog(fixture(.cn)) { request in
                XCTAssertEqual(request.url?.host, "copilot.tencent.com")
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
                paths.append(request.url?.path ?? "")
                if paths.count == 1 { return (status, Data("unrecognized-response".utf8)) }
                return (200, Data(#"{"Response":{"Models":[{"id":"cn-fallback"}]}}"#.utf8))
            }
            XCTAssertEqual(paths, ["/v3/config", "/v2/enterprises/personal/models"])
            XCTAssertEqual(models.map { $0.id }, ["cn-fallback"])
        }
        var attempts = 0
        do {
            _ = try await R25Buddy.catalog(fixture(.cn)) { _ in
                attempts += 1
                return (404, Data())
            }
            XCTFail("Expected unavailable directory")
        } catch {
            XCTAssertEqual(error as? R25Buddy.Failure, .catalogUnavailable)
        }
        XCTAssertEqual(attempts, 2)
    }

    func testDirectoryNeverFallsBackForPermissionRateLimitOrEmpty() async {
        let cases: [(R25Region, Int, String, R25Buddy.Failure)] = [
            (.cn, 401, "private-fixture", .unauthorized),
            (.cn, 403, "private-fixture", .rejected),
            (.cn, 429, "private-fixture", .rateLimited),
            (.cn, 302, "private-fixture", .unavailable),
            (.cn, 503, "private-fixture", .unavailable),
            (.cn, 200, #"{"models":[]}"#, .noModels),
            (.cn, 200, #"{"models":[{"id":"hidden"}],"agents":[{"name":"cli","models":[]}]}"#, .noModels),
            (.cn, 200, #"{"Response":{"Error":{"Code":"Forbidden","Message":"private-fixture"}}}"#, .rejected),
            (.cn, 200, #"{"data":{"error":{"code":"rate_limit_exceeded","message":"private-fixture"}}}"#, .rateLimited),
            (.cn, 200, #"{"code":403,"message":"private-fixture"}"#, .rejected),
            (.cn, 200, #"{"data":null,"Response":{"statusCode":"429","message":"private-fixture"}}"#, .rateLimited),
            (.global, 404, "private-fixture", .catalogUnavailable),
            (.global, 200, "private-fixture", .invalidResponse)
        ]
        for (region, status, body, expected) in cases {
            var count = 0
            do {
                _ = try await R25Buddy.catalog(fixture(region)) { _ in
                    count += 1
                    return (status, Data(body.utf8))
                }
                XCTFail("Expected directory failure for " + String(status))
            } catch {
                XCTAssertEqual(error as? R25Buddy.Failure, expected)
                XCTAssertFalse(R25Buddy.userMessage(error).contains("private-fixture"))
            }
            XCTAssertEqual(count, 1)
        }
    }

    func testMigratedCatalogAndFormatFallbackAreRegionScoped() async throws {
        for (domain, region) in [("www.codebuddy.cn", R25Region.cn), ("workbuddy.ai", .global)] {
            let blob = try JSONSerialization.data(withJSONObject: ["accounts": [[
                "uid": "fixture-id", "domain": domain, "access_token": "fake-value-for-test"
            ]]])
            let account = try XCTUnwrap(R25Transfer.decode(blob).first)
            XCTAssertEqual(account.region, region)
            var count = 0
            let models = try await R25Buddy.catalog(account) { request in
                count += 1
                XCTAssertEqual(request.url?.host, region == .cn ? "copilot.tencent.com" : "www.workbuddy.ai")
                if count == 1 {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Product"), "SaaS")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Domain"), region == .cn ? nil : domain)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Requested-With"), region == .cn ? nil : "XMLHttpRequest")
                    if region == .cn { return (400, Data()) }
                }
                return (200, Data(#"{"code":0,"data":{"models":[{"id":"m"}]}}"#.utf8))
            }
            XCTAssertEqual(count, region == .cn ? 2 : 1)
            XCTAssertEqual(models.first?.id, "m")
        }
    }

    func testOrganizationHeadersRequireMatchingInternationalAccount() async throws {
        for (domain, uid, org, expected) in [("workbuddy.ai", "demo", "org-42", true),
                                              ("workbuddy.ai", "other", "org-42", false),
                                              ("workbuddy.ai", "demo", "org\nx", false),
                                              ("workbuddy.cn", "demo", "org-42", false)] {
            let fields: [String: Any] = ["uid": "demo", "domain": domain, "access_token": "test-only",
                "auth_raw": ["account": ["uid": uid, "enterpriseId": org]]]
            let data = try JSONSerialization.data(withJSONObject: [fields])
            let account = try XCTUnwrap(R25Transfer.decode(data).first)
            let restored = try JSONDecoder().decode(R25Account.self, from: JSONEncoder().encode(account))
            XCTAssertEqual(account.id, restored.id)
            _ = try await R25Buddy.catalog(restored) { request in
                for header in ["X-Enterprise-Id", "X-Tenant-Id"] {
                    XCTAssertEqual(request.value(forHTTPHeaderField: header), expected ? org : nil)
                }
                return (200, Data(#"{"models":[{"id":"m"}]}"#.utf8))
            }
        }
    }

    func testInternationalFormatRejectionDoesNotSwitchRegion() async throws {
        var calls = 0
        do {
            _ = try await R25Buddy.catalog(fixture(.global, key: false)) { _ in
                calls += 1
                return (422, Data())
            }
            XCTFail("Expected a format rejection")
        } catch { XCTAssertEqual(error as? R25Buddy.Failure, .badRequest(422)) }
        XCTAssertEqual(calls, 1)
    }

    func testInternationalCatalogFormatRejectionDoesNotFallbackToCN() async {
        for status in [400, 422] {
            var requests = [URLRequest]()
            do {
                _ = try await R25Buddy.catalog(fixture(.global)) { request in
                    requests.append(request)
                    return (status, Data())
                }
                XCTFail("Expected an unavailable international catalog")
            } catch {
                XCTAssertEqual(error as? R25Buddy.Failure, .badRequest(status))
            }
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.url?.host, "www.workbuddy.ai")
            XCTAssertEqual(requests.first?.url?.path, "/v3/config")
        }
    }

    func testCatalogAppliesOnlyExplicitValidatedUserAgent() async throws {
        var seen: URLRequest?
        _ = try await R25Buddy.catalog(fixture(.global), userAgent: "MinisPro/1.10") { request in
            seen = request
            return (200, Data(#"{"models":[{"id":"m"}]}"#.utf8))
        }
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "User-Agent"), "MinisPro/1.10")
        for invalid in ["", String(repeating: "x", count: 513), "bad\nua"] {
            do {
                _ = try await R25Buddy.catalog(fixture(.global), userAgent: invalid) { _ in
                    XCTFail("Invalid User-Agent must not reach transport")
                    return (200, Data())
                }
                XCTFail("Expected invalid User-Agent")
            } catch { XCTAssertEqual(error as? R25Buddy.Failure, .invalid) }
        }
    }

    func testNetworkDiagnosticsUseCodeAndHideUnderlyingDetails() async {
        let error = NSError(domain: NSURLErrorDomain, code: URLError.Code.timedOut.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "private-fixture https://example.org/query"])
        let message = R25Buddy.userMessage(error)
        XCTAssertEqual(message, R25Buddy.userMessage(R25Buddy.Failure.timedOut))
        XCTAssertFalse(message.contains("private-fixture"))
        XCTAssertFalse(message.contains("https://"))
        XCTAssertEqual(R25Buddy.userMessage(NSError(domain: "private-fixture", code: 401)),
                       R25Buddy.userMessage(R25Buddy.Failure.unavailable))
        var attempts = 0
        do {
            _ = try await R25Buddy.catalog(fixture(.cn)) { _ in
                attempts += 1
                throw error
            }
            XCTFail("Expected timeout")
        } catch {
            XCTAssertEqual(error as? R25Buddy.Failure, .timedOut)
            XCTAssertFalse(error.localizedDescription.contains("private-fixture"))
        }
        XCTAssertEqual(attempts, 1)
    }

    func testCancelledDirectoryDoesNotFallback() async {
        var attempts = 0
        do {
            _ = try await R25Buddy.catalog(fixture(.cn)) { _ in
                attempts += 1
                throw URLError(.cancelled)
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(attempts, 1)
    }

    func testReportedLimitsNeverTreatStatusOrRequestedCountAsCapacity() {
        func parse(_ text: String) -> R25LimitHint? {
            R25LimitHint.parse(text, entryID: "e", sessionID: "s")
        }
        XCTAssertNil(parse("503 Service Unavailable"))
        XCTAssertNil(parse("429 requests remaining 0, max_turns: 100"))
        XCTAssertNil(parse("context_length_exceeded: requested 420000 tokens"))
        XCTAssertEqual(parse("maximum context length is 320,000 tokens, requested 420000 tokens")?.tokens, 320000)
        XCTAssertEqual(parse("session_turn_limit_exceeded: max_user_turns: 100")?.turns, 100)
        XCTAssertNil(parse("session_turn_limit_exceeded: max_model_turns: 20"))
    }

    func testChatKeepsToolPairs() throws {
        let payload: [String: Any] = ["model": "test", "max_completion_tokens": 256, "messages": [
            ["role": "developer", "content": "instruction"],
            ["role": "assistant", "tool_calls": [["id": "call-1"]]],
            ["role": "tool", "tool_call_id": "call-1", "content": "done"]
        ] as [[String: Any]]]
        let bytes = try R25Buddy.chatPayload(JSONSerialization.data(withJSONObject: payload), region: .cn)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["max_tokens"] as? Int, 256)
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertEqual(messages.last?["tool_call_id"] as? String, "call-1")
    }

    private func chatObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testGlobalChatCorrelationIsRequestScopedAndNeverSentToCatalog() throws {
        let account = fixture(.global, key: false)
        let body = Data(#"{"model":"fixture","messages":[{"role":"user","content":"test"}]}"#.utf8)
        let fields = ["X-Conversation-ID", "X-Conversation-Request-ID", "X-Conversation-Message-ID"]
        let probe = try R25Buddy.chatRequest(account, body: body, expectedAccount: account)
        let chat = try R25Buddy.chatRequest(account, body: body)
        let domestic = try R25Buddy.chatRequest(fixture(.cn), body: body)
        let catalog = try R25Buddy.authorized(account, path: "/v3/config")
        var identifiers = Set<UUID>()
        for field in fields {
            for request in [probe, chat] {
                let raw = try XCTUnwrap(request.value(forHTTPHeaderField: field))
                let id = try XCTUnwrap(UUID(uuidString: raw))
                XCTAssertTrue(identifiers.insert(id).inserted)
            }
            XCTAssertNil(catalog.value(forHTTPHeaderField: field))
            XCTAssertNil(domestic.value(forHTTPHeaderField: field))
        }
        XCTAssertEqual(R32Refusal.classify(Data(#"{"code":11128}"#.utf8)), .conversation)
        XCTAssertEqual(R32Refusal.classify(Data(#"{"error":{"code":"11128"}}"#.utf8)), .conversation)
        XCTAssertNil(R32Refusal.classify(Data(#"{"message":"11128"}"#.utf8)))
    }

    func testInternationalQuickTestPayloadStartsWithSystemAndKeepsCatalogID() throws {
        let catalog = try JSONSerialization.data(withJSONObject: ["models": [["id": "test-family/model-v2", "name": "Display label"]]])
        let model = try XCTUnwrap(R25Buddy.decodeCatalog(catalog).first)
        let body = try JSONSerialization.data(withJSONObject: [
            "model": model.id, "messages": [["role": "user", "content": "Reply OK."]],
            "max_completion_tokens": 64, "stream_options": ["include_usage": true], "stream": false
        ] as [String: Any])
        let account = fixture(.global)
        let request = try R25Buddy.chatRequest(account, body: body, expectedAccount: account)
        XCTAssertEqual(request.url?.absoluteString, "https://www.workbuddy.ai/v2/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "User-Agent"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        let object = try chatObject(request)
        XCTAssertEqual(object["model"] as? String, "test-family/model-v2")
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual(object["max_tokens"] as? Int, 64)
        XCTAssertNil(object["max_completion_tokens"])
        XCTAssertNil(object["stream_options"])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages.last?["content"], "Reply OK.")

        let cnRequest = try R25Buddy.chatRequest(fixture(.cn), body: body)
        XCTAssertEqual(cnRequest.url?.absoluteString, "https://copilot.tencent.com/v2/chat/completions")
        let cnMessages = try XCTUnwrap(try chatObject(cnRequest)["messages"] as? [[String: String]])
        XCTAssertEqual(cnMessages, [["role": "user", "content": "Reply OK."]])
    }

    func testInternationalAgentPayloadPreservesPromptToolHistoryAndModelSelection() throws {
        let messages: [[String: Any]] = [
            ["role": "developer", "content": "Keep this exact instruction."],
            ["role": "user", "content": "Look up this fixture."],
            ["role": "assistant", "tool_calls": [["id": "fixture-call"]], "reasoning_content": "fixture reasoning"],
            ["role": "tool", "tool_call_id": "fixture-call", "content": "fixture result"]
        ]
        let choice: [String: Any] = ["type": "function", "function": ["name": "fixture_lookup"]]
        let tools = [choice]
        let payload: [String: Any] = [
            "model": "deepseek-v4.1-flash", "messages": messages, "max_tokens": 512, "max_completion_tokens": 256,
            "tools": tools, "tool_choice": choice,
            "reasoning_effort": " OFF ", "temperature": 0.5
        ]
        func object(_ changes: [String: Any] = [:]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: payload.merging(changes) { _, new in new })
            return try chatObject(R25Buddy.chatRequest(fixture(.global), body: data))
        }
        let request = try object()
        XCTAssertEqual(request["model"] as? String, "deepseek-v4.1-flash")
        XCTAssertEqual(request["max_tokens"] as? Int, 512)
        XCTAssertNil(request["reasoning_effort"])
        XCTAssertEqual(request["temperature"] as? Double, 0.5)
        XCTAssertEqual(request["tool_choice"] as? String, "fixture_lookup")
        XCTAssertNotNil(request["tools"])
        let history = try XCTUnwrap(request["messages"] as? [[String: Any]])
        XCTAssertEqual(history.map { $0["role"] as? String }, ["system", "user", "assistant", "tool"])
        XCTAssertEqual(history.first?["content"] as? String, "Keep this exact instruction.")
        XCTAssertEqual(history.last?["tool_call_id"] as? String, "fixture-call")
        XCTAssertEqual((history[2]["tool_calls"] as? [[String: String]])?.first?["id"], "fixture-call")
        XCTAssertEqual(history[2]["reasoning"] as? String, "fixture reasoning")

        let alias = try object(["model": "default-model", "reasoning_effort": "off", "tool_choice": ["type": "auto"]])
        XCTAssertEqual(alias["model"] as? String, "default-model")
        XCTAssertEqual(alias["reasoning_effort"] as? String, "off")
        XCTAssertEqual(alias["tool_choice"] as? String, "auto")
        let none = try object(["reasoning_effort": "high", "tool_choice": "none"])
        XCTAssertEqual(none["reasoning_effort"] as? String, "high")
        XCTAssertNil(none["tool_choice"])
        XCTAssertNil(none["tools"])
    }

    func testFixedProbeCancelsOnAuthorizationChange() throws {
        let expected = fixture(.global)
        var rotated = expected
        rotated.accessToken = "fixture-rotated-not-a-key"
        let body = Data() // Snapshot must be checked before throwing a format error.
        XCTAssertThrowsError(try R25Buddy.chatRequest(rotated, body: body, expectedAccount: expected)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testInternationalInferenceDiagnosticsOnlyExposeStageAndSafeError() throws {
        let malformed = Data("private-fixture".utf8)
        XCTAssertThrowsError(try R25Buddy.chatRequest(fixture(.global), body: malformed)) { error in
            XCTAssertEqual(error as? R25Buddy.Failure, .invalid)
            XCTAssertFalse(error.localizedDescription.contains("private-fixture"))
        }
        XCTAssertEqual(R31BuddyDiagnostics.message(.requestFormat), "stage=request_format")
        XCTAssertEqual(R31BuddyDiagnostics.message(.connect), "stage=connect")
        XCTAssertEqual(R31BuddyDiagnostics.message(.http, status: 400), "stage=http status=400")
        XCTAssertEqual(R31BuddyDiagnostics.message(.http, status: 429), "stage=http status=429")
        XCTAssertEqual(R31BuddyDiagnostics.message(.http, status: -1), "stage=http")
        XCTAssertEqual(R31BuddyDiagnostics.message(.stream, status: 401), "stage=stream")
        XCTAssertEqual(R25Buddy.streamFailure(400), .badRequest(400))
        XCTAssertEqual(R25Buddy.streamFailure(429), .rateLimited)
        XCTAssertEqual(R25Buddy.streamFailure(401), .unauthorized)
    }

    func testInternational400ClassificationAcceptsNestedDataEnvelopeAndOnlyFixedFields() throws {
        let nested = Data(#"{"data":{"error":{"code":"context_length_exceeded","message":"private-fixture"}}}"#.utf8)
        XCTAssertEqual(R32Refusal.classify(nested), .context)

        let parameter = Data(#"{"data":{"error":{"param":"reasoning_effort.mode","message":"private-fixture"}}}"#.utf8)
        XCTAssertEqual(R32Refusal.classify(parameter), .parameters)

        let unrecognizedText = Data(#"{"data":{"error":{"message":"context_length_exceeded private-fixture"}}}"#.utf8)
        XCTAssertNil(R32Refusal.classify(unrecognizedText))
        XCTAssertFalse(R25Buddy.userMessage(R25Buddy.Failure.badRequest(400)).contains("private-fixture"))
    }

    func testStreamErrorDoesNotBecomeAnEmptySuccess() {
        XCTAssertThrowsError(try R25Buddy.validateEvent(["error": ["message": "private-fixture"]])) { error in
            XCTAssertFalse(error.localizedDescription.contains("private-fixture"))
        }
        XCTAssertThrowsError(try R25Buddy.validateEvent(["type": "response.failed"]))
        XCTAssertNoThrow(try R25Buddy.validateEvent(["error": NSNull()]))
    }

    func testUnknownIsNotFree() {
        XCTAssertNil(R25Buddy.remaining([:]))
        XCTAssertNil(R25Buddy.remaining(["Packages": [["CycleTotalCapacity": 16]]]))
        XCTAssertEqual(R25Buddy.remaining(["CreditGroups": [["CycleTotalCapacity": "17", "CycleUsedCapacity": "4"]],
                                           "Packages": [["CycleRemainCapacity": 13]]]), "13")
    }

    func testCatalogAttachesOnlyExactKnownPromotionAndTierBadges() throws {
        let payload: [String: Any] = ["data": [
            "models": [["id": "deepseek-v4.1-flash"], ["id": "deepseek-v4.1-flash-sg"], ["id": "other"]],
            "modelPromotions": [
                ["id": "flash-free", "enabled": true, "modelIds": ["deepseek-v4.1-flash"],
                 "badge": ["label": "限时免费", "display": "activeOnly"],
                 "discount": ["discountedCredits": "0x"],
                 "schedule": ["validFrom": "2026-12-01T00:00:00+08:00", "validUntil": "2027-02-01T00:00:00+08:00"]],
                ["id": "not-free", "modelIds": ["deepseek-v4.1-flash-sg"], "badge": ["label": "Not Free"]],
                ["id": "unrelated-media", "tags": ["video"]]
            ],
            "modelTiers": [["id": "flash-pro", "modelIds": ["other"],
                              "badge": ["label": "Pro Only"], "requiredUserType": "standard"]]
        ]]
        let models = R25Buddy.parseModels(payload)
        XCTAssertEqual(models.first(where: { $0.id == "deepseek-v4.1-flash" })?.workBuddyBadges?.map(\.id), ["flash-free"])
        XCTAssertNil(models.first(where: { $0.id == "deepseek-v4.1-flash-sg" })?.workBuddyBadges)
        let other = try XCTUnwrap(models.first(where: { $0.id == "other" })?.workBuddyBadges)
        XCTAssertEqual(R32BuddyBadge.activeLabels(other, now: Date(timeIntervalSince1970: 1_800_000_000)), ["Pro Only"])
    }

    func testBadgeDailyWindowAndUnknownLabelsFailClosed() throws {
        let payload: [String: Any] = ["models": [["id": "m"]], "modelPromotions": [
            ["id": "night", "modelIds": ["m"], "badge": ["label": "夜间折扣", "display": "activeOnly"],
             "discount": ["discountedCredits": "0.5x"],
             "schedule": ["timezone": "Asia/Shanghai", "daily": [["start": "23:00", "end": "07:50"]]]],
            ["id": "unknown", "modelIds": ["m"], "badge": ["label": "membership priority"]]
        ]]
        let model = try XCTUnwrap(R25Buddy.parseModels(payload).first)
        let badges = try XCTUnwrap(model.workBuddyBadges)
        let morning = ISO8601DateFormatter().date(from: "2027-01-01T18:00:00Z")!
        let daytime = ISO8601DateFormatter().date(from: "2027-01-02T12:00:00Z")!
        XCTAssertEqual(R32BuddyBadge.activeLabels(badges, now: morning), ["限时折扣"])
        XCTAssertEqual(R32BuddyBadge.activeLabels(badges, now: daytime), [])
        XCTAssertEqual(R32BuddyBadge.activeLabels(nil, now: morning), [])
    }

    func testInternationalInferenceAndCatalogCarryOnlyVerifiedOAuthContext() throws {
        var oauth = fixture(.global, key: false)
        oauth.transferDomain = "www.workbuddy.ai"
        oauth.enterpriseID = "org-42"
        let body = try JSONSerialization.data(withJSONObject: ["model": "deepseek-v4.1-flash",
            "messages": [["role": "user", "content": "Reply OK."]],
            "max_tokens": 1, "stream": true] as [String: Any])
        let request = try R25Buddy.chatRequest(oauth, body: body)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Enterprise-Id"), "org-42")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Tenant-Id"), "org-42")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Domain"), "www.workbuddy.ai")
        var apiKey = fixture(.global, key: true)
        apiKey.transferDomain = "www.workbuddy.ai"
        apiKey.enterpriseID = "org-42"
        let keyRequest = try R25Buddy.chatRequest(apiKey, body: body)
        XCTAssertNil(keyRequest.value(forHTTPHeaderField: "X-Enterprise-Id"))
        XCTAssertNil(keyRequest.value(forHTTPHeaderField: "X-Domain"))
    }
}
