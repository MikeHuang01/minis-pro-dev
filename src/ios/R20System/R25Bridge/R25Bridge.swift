import Foundation
import CoreFoundation

/// A regional gateway never uses a conversation binding. Only a local opaque
/// ID is retained, and no account is implicitly shared when a model is enabled.
enum R26GatewayGrants {
    private static func key(_ region: R25Region) -> String { "R26.gateway.account." + region.rawValue }
    static func selected(_ region: R25Region, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(region))
    }
    static func set(_ id: String?, region: R25Region, defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: key(region))
    }
    static func revoke(_ id: String, defaults: UserDefaults = .standard) {
        for region in R25Region.allCases where selected(region, defaults: defaults) == id {
            defaults.removeObject(forKey: key(region))
        }
    }
}

enum R25Bridge {
    enum RPC: String, Sendable {
        case chat = "/v1/chat/completions"
        case messages = "/v1/messages"
        case responses = "/v1/responses"

        var operation: String { String(rawValue.dropFirst(4)) }
        var fields: Set<String> {
            let common: Set<String> = ["model", "stream", "metadata", "tools", "tool_choice", "temperature", "top_p"]
            switch self {
            case .chat:
                return common.union(["messages", "max_tokens", "max_completion_tokens", "frequency_penalty", "presence_penalty", "stop", "seed", "n", "logit_bias", "logprobs", "top_logprobs", "stream_options", "response_format", "reasoning_effort", "parallel_tool_calls", "store", "modalities", "audio", "prediction", "service_tier", "user", "verbosity"] )
            case .messages:
                return common.union(["messages", "max_tokens", "system", "stop_sequences", "top_k", "thinking", "output_config", "service_tier"] )
            case .responses:
                return common.union(["input", "instructions", "max_output_tokens", "max_tool_calls", "parallel_tool_calls", "previous_response_id", "reasoning", "text", "truncation", "include", "store", "service_tier", "user", "stream_options"] )
            }
        }
    }

    struct Route: Sendable {
        let publicID: String
        let upstreamModel: String
        let rpc: RPC
        let target: Target
    }

    enum Target: Sendable {
        case buddy(String)
        case key(URL, instanceID: String)
    }

    enum Failure: Error {
        case invalid, missingModel, unsupported, streamRequired, unavailable, upstream(Int)

        var report: (Int, String) {
            switch self {
            case .invalid: return (400, "invalid_request")
            case .missingModel: return (404, "model_not_found")
            case .unsupported: return (400, "protocol_not_supported_for_model")
            case .streamRequired: return (400, "stream_required_for_model")
            case .unavailable: return (503, "model_unavailable")
            case .upstream(let status):
                switch status {
                case 400, 413, 422: return (status, "upstream_rejected_request")
                case 429: return (429, "upstream_rate_limited")
                case 408, 504: return (504, "upstream_timeout")
                default: return (502, "upstream_request_failed")
                }
            }
        }
    }

    @MainActor static func eligibleModelIDs() -> Set<String> {
        Set(routes().map(\.publicID))
    }

    @MainActor private static func routes(allowed: Set<String>? = nil) -> [Route] {
        if let allowed, allowed.isEmpty { return [] }
        let store = ProviderConfigStore.shared
        return store.instances.filter(\.isEnabled).flatMap { instance -> [Route] in
            let rpc: RPC
            let target: Target
            if let region = R26Pool.region(instance.id) {
                guard let id = R26GatewayGrants.selected(region) else { return [] }
                rpc = .chat
                target = .buddy(id)
            } else if let accountID = R25Buddy.accountID(instance.id) {
                rpc = .chat
                target = .buddy(accountID)
            } else {
                guard instance.credentialType == .apiKey, !instance.azureMode, !instance.isOpenCodeChannel else { return [] }
                let defaultBase: String
                switch instance.providerType {
                case .openAI: rpc = .chat; defaultBase = "https://api.openai.com"
                case .openAIResponses: rpc = .responses; defaultBase = "https://api.openai.com"
                case .anthropic: rpc = .messages; defaultBase = "https://api.anthropic.com"
                case .openRouter: rpc = .chat; defaultBase = "https://openrouter.ai/api"
                case .xAI: rpc = .chat; defaultBase = "https://api.x.ai"
                default: return []
                }
                let base = instance.resolvedBaseURL(default: defaultBase)
                guard let url = endpoint(base: base.url, appendV1: base.appendV1, rpc: rpc) else { return [] }
                target = .key(url, instanceID: instance.id)
            }
            return store.entries(for: instance.id).compactMap { entry in
                guard allowed?.contains(entry.id) ?? true, !entry.isHidden, !entry.isUnavailableFromProvider,
                      !entry.baseModel.id.isEmpty else { return nil }
                // Regional entries are a union. A gateway grant is for ONE local
                // account, not every account that contributed to this region.
                if R26Pool.region(instance.id) != nil, case .buddy(let id) = target,
                   !R26Pool.knownModel(entry.baseModel.id, accountID: id) { return nil }
                return Route(publicID: entry.id, upstreamModel: entry.baseModel.id, rpc: rpc, target: target)
            }
        }
    }

    static func endpoint(base: String, appendV1: Bool, rpc: RPC) -> URL? {
        guard let baseURL = URL(string: URLBuilding.stripEndpointSuffix(base)), let parts = httpsParts(baseURL) else { return nil }
        var result = parts
        let path = parts.percentEncodedPath.split(separator: "/").joined(separator: "/")
        let suffix = appendV1 && !path.hasSuffix("/v1") && path != "v1" ? rpc.rawValue : "/" + rpc.operation
        result.percentEncodedPath = (path.isEmpty ? "" : "/" + path) + suffix
        return result.url
    }

    private static func httpsParts(_ url: URL) -> URLComponents? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              host.contains("."), !host.contains(":"), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        // Only configured DNS endpoints, not literal IPs, localhost or mDNS.
        let name = String(host.reversed().drop(while: { $0 == "." }).reversed())
        guard name.contains("."), !name.hasSuffix(".localhost"), !name.hasSuffix(".local"),
              name.split(separator: ".").last?.first?.isLetter == true else { return nil }
        return parts
    }

    static func publishedIDs(_ routes: [Route], allowed: Set<String>) -> [String] {
        Set(routes.lazy.map(\.publicID).filter { allowed.contains($0) }).sorted()
    }

    static func prepare(body: Data, rpc: RPC, routes: [Route], allowed: Set<String>) throws -> (Route, Data, Bool) {
        guard let json = try? JSONSerialization.jsonObject(with: body),
              var payload = json as? [String: Any], let id = payload["model"] as? String,
              !id.isEmpty, Set(payload.keys).isSubset(of: rpc.fields) else { throw Failure.invalid }
        guard allowed.contains(id), let route = routes.first(where: { $0.publicID == id }) else { throw Failure.missingModel }
        guard rpc == route.rpc else { throw Failure.unsupported }
        // Definitions for client-side tools are data only. Executable server-side tool
        // types (e.g. remote MCP, with their own target and headers) are not published.
        if let definitions = payload["tools"] {
            guard let tools = definitions as? [[String: Any]], tools.allSatisfy({ tool in
                if let type = tool["type"] as? String {
                    return rpc == .messages ? type == "custom" : (type == "function" || type == "custom")
                }
                return rpc == .messages && tool["type"] == nil
            }) else { throw Failure.invalid }
        }
        let stream: Bool
        if let value = payload["stream"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Failure.invalid }
            stream = flag.boolValue
        } else { stream = false }
        if case .buddy = route.target, !stream { throw Failure.streamRequired }
        payload["model"] = route.upstreamModel
        return (route, try JSONSerialization.data(withJSONObject: payload), stream)
    }

    static func apiRequest(route: Route, key: String, body: Data, stream: Bool) throws -> URLRequest {
        guard case .key(let url, _) = route.target, httpsParts(url) != nil,
              !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.unavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if route.rpc == .messages {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func handle(path: String, body: Data, writer: R25ResponseWriter, allowed: Set<String>) async {
        var started = false
        var streamingRPC: RPC?
        do {
            try Task.checkCancellation()
            let candidates = await routes(allowed: allowed)
            if path == "/v1/models" {
                let models = publishedIDs(candidates, allowed: allowed).map { ["id": $0, "object": "model", "owned_by": "gateway"] }
                let data = try JSONSerialization.data(withJSONObject: ["object": "list", "data": models])
                started = true
                try await writer.start(status: 200, contentType: "application/json")
                try await writer.write(data)
                return
            }
            guard let rpc = RPC(rawValue: path) else { throw Failure.missingModel }
            let (route, payload, stream) = try prepare(body: body, rpc: rpc, routes: candidates, allowed: allowed)
            let request: URLRequest
            switch route.target {
            case .buddy(let accountID):
                // Check the grant again after resolving the local credential.
                do { request = try await R25Buddy.request(accountID: accountID, body: payload) }
                catch { throw Failure.unavailable }
                guard await routes(allowed: [route.publicID]).contains(where: { current in
                    guard case .buddy(let currentID) = current.target else { return false }
                    return currentID == accountID && current.upstreamModel == route.upstreamModel
                }) else { throw Failure.missingModel }
                guard let url = request.url, httpsParts(url) != nil, request.httpMethod == "POST",
                      R25Region.allCases.contains(where: { url.absoluteString == R25Buddy.base($0) + "/chat/completions" })
                else { throw Failure.unavailable }
            case .key(_, let instanceID):
                guard let key = ProviderKeychainHelper.loadAPIKey(instanceId: instanceID) else { throw Failure.unavailable }
                request = try apiRequest(route: route, key: key, body: payload, stream: stream)
            }
            try Task.checkCancellation()
            let session = URLSession(configuration: sessionConfiguration(), delegate: R25NoRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            try await withTaskCancellationHandler {
                let (bytes, rawResponse) = try await session.bytes(for: request)
                guard let response = rawResponse as? HTTPURLResponse else { throw Failure.upstream(502) }
                guard response.statusCode == 200 else { throw Failure.upstream(response.statusCode) }
                let expectedType = stream ? "text/event-stream" : "application/json"
                guard response.mimeType?.lowercased() == expectedType else { throw Failure.upstream(502) }
                if stream {
                    started = true
                    try await writer.start(status: response.statusCode, contentType: expectedType)
                    streamingRPC = rpc
                    try await relay(bytes) { event in
                        do { try await writer.write(event) }
                        catch { throw CancellationError() }
                    }
                } else {
                    var data = Data()
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        data.append(byte)
                        guard data.count <= 8 * 1024 * 1024 else { throw Failure.upstream(502) }
                    }
                    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          !isErrorPayload(object) else { throw Failure.upstream(502) }
                    started = true
                    try await writer.start(status: response.statusCode, contentType: expectedType)
                    try await writer.write(data)
                }
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            let failure = (error as? Failure) ?? .upstream((error as? URLError)?.code == .timedOut ? 504 : 502)
            let (status, code) = failure.report
            do {
                if let streamingRPC {
                    try await writer.write(errorEvent(rpc: streamingRPC, code: code))
                } else if !started {
                    try await writer.start(status: status, contentType: "application/json")
                    try await writer.write(errorData(rpc: RPC(rawValue: path), code: code))
                }
            } catch { /* Downstream is gone; never expose diagnostics. */ }
        }
    }

    static func relay<S: AsyncSequence>(_ bytes: S, write: (Data) async throws -> Void) async throws where S.Element == UInt8 {
        var frame = Data()
        var lineIsEmpty = true
        var lastWasCR = false
        for try await byte in bytes {
            try Task.checkCancellation()
            if byte == 10 && lastWasCR {
                lastWasCR = false
                continue
            }
            lastWasCR = byte == 13
            let lineBreak = lastWasCR || byte == 10
            frame.append(lineBreak ? 10 : byte)
            guard frame.count <= 512 * 1024 else { throw Failure.upstream(502) }
            if lineBreak {
                if lineIsEmpty {
                    guard !isErrorEvent(frame) else { throw Failure.upstream(502) }
                    // Await each downstream send before consuming another upstream event.
                    try await write(frame)
                    frame.removeAll(keepingCapacity: true)
                }
                lineIsEmpty = true
            } else { lineIsEmpty = false }
        }
        // An incomplete frame must not turn into a fabricated successful event.
        if !frame.isEmpty { throw Failure.upstream(502) }
    }

    static func isErrorEvent(_ event: Data) -> Bool {
        guard var text = String(data: event, encoding: .utf8) else { return true }
        if text.unicodeScalars.first?.value == 0xFEFF { text.unicodeScalars.removeFirst() }
        let newline = String(UnicodeScalar(UInt8(10)))
        var dataLines: [String] = []
        for line in text.components(separatedBy: newline) {
            let field = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = field.first else { continue }
            let value = field.count == 2 ? String(field[1]) : ""
            if name == "event", isErrorType(value.trimmingCharacters(in: .whitespacesAndNewlines)) { return true }
            if name == "data" { dataLines.append(value.first == " " ? String(value.dropFirst()) : value) }
        }
        guard !dataLines.isEmpty else { return false } // SSE comment or heartbeat
        let payload = dataLines.joined(separator: newline).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload == "[DONE]" { return false }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return true }
        return isErrorPayload(object)
    }

    private static func isErrorType(_ type: String?) -> Bool {
        type == "error" || type == "response.failed" || type == "response.error"
    }

    private static func isErrorPayload(_ object: [String: Any]) -> Bool {
        (object["error"].map { !($0 is NSNull) } ?? false) || isErrorType(object["type"] as? String)
            || object["status"] as? String == "failed"
    }

    static func errorData(rpc: RPC?, code: String, stream: Bool = false) throws -> Data {
        let object: [String: Any]
        switch rpc {
        case .messages: object = ["type": "error", "error": ["type": "api_error", "message": code]]
        case .responses where stream: object = ["type": "error", "code": code, "message": code, "param": NSNull()]
        default: object = ["error": ["type": "api_error", "code": code, "message": code]]
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    static func errorEvent(rpc: RPC, code: String) throws -> Data {
        let newline = String(UnicodeScalar(UInt8(10)))
        var frame = Data((rpc == .chat ? "data: " : "event: error" + newline + "data: ").utf8)
        frame.append(try errorData(rpc: rpc, code: code, stream: true))
        frame.append(contentsOf: [10, 10])
        return frame
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        return configuration
    }
}

final class R25NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
