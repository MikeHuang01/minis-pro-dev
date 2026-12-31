import Foundation

/// Only opaque IDs enter the shared provider configuration. No exported URL,
/// header, model override or gateway client can choose a credential destination.
enum R25Buddy {
    private static let prefix = "r25-workbuddy-"
    static func instanceID(_ account: R25Account) -> String { prefix + account.id }
    static func accountID(_ instanceID: String) -> String? {
        guard instanceID.hasPrefix(prefix) else { return nil }
        let key = String(instanceID.dropFirst(prefix.count))
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return key
    }

    static func base(_ region: R25Region) -> String {
        region == .cn ? "https://copilot.tencent.com/v2" : "https://www.workbuddy.ai/v2"
    }

    @MainActor static func install(_ account: R25Account, models: [LLMModel]) {
        guard !models.isEmpty else { return }
        let store = ProviderConfigStore.shared
        let id = instanceID(account)
        if store.instance(for: id) == nil {
            let name = account.region == .cn ? "WorkBuddy" : "WorkBuddy AI"
            // Never copy the account nickname (possibly a phone number) to sync or logs.
            store.addInstance(ProviderInstance(id: id, label: name + " · " + String(account.id.prefix(6)),
                providerType: .openAI, credentialType: .apiKey, customBaseURL: base(account.region), appendV1Suffix: false))
        }
        store.addSubscriptionModels(models, instanceID: id)
    }

    @MainActor static func forget(_ account: R25Account) {
        let store = ProviderConfigStore.shared
        let id = instanceID(account)
        if store.instance(for: id) != nil { store.removeInstance(id) }
    }

    enum Failure: LocalizedError {
        case missing, expired, rejected, invalid, noModels, unsupported, unavailable
        var errorDescription: String? {
            switch self {
            case .missing: return "WorkBuddy：请先在本机导入或添加账号。"
            case .expired: return "WorkBuddy：授权已过期，请重新授权或更新账号。"
            case .rejected: return "WorkBuddy：服务拒绝了请求，请检查授权和套餐权限。"
            case .invalid: return "WorkBuddy：账号或请求格式无效。"
            case .noModels: return "WorkBuddy：未获取到模型，请保留现有列表或手动添加模型 ID。"
            case .unsupported: return "该账号签发区域不支持此服务，请使用对应的官方授权。"
            case .unavailable: return "WorkBuddy：服务暂不可用。"
            }
        }
    }

    private static func stored(_ id: String) async throws -> R25Account {
        let accounts = try await R25Vault.shared.accounts()
        guard let account = accounts.first(where: { $0.id == id }) else { throw Failure.missing }
        return account
    }

    static func authorized(_ account: R25Account, path: String) throws -> URLRequest {
        guard R25Account.validToken(account.accessToken),
              let root = URL(string: base(account.region)),
              let endpoint = URL(string: path, relativeTo: root)?.absoluteURL,
              endpoint.host == root.host, endpoint.scheme == "https", endpoint.port == nil,
              endpoint.user == nil, endpoint.password == nil else { throw Failure.invalid }
        if let expiry = account.expiresAt, expiry <= Date() { throw Failure.expired }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + account.accessToken, forHTTPHeaderField: "Authorization")
        if account.isAPIKey {
            request.setValue(account.accessToken, forHTTPHeaderField: "X-API-Key")
            request.setValue("anonymous_" + String(account.accessToken.suffix(8)), forHTTPHeaderField: "X-User-Id")
        } else {
            guard R25Account.validToken(account.uid) else { throw Failure.invalid }
            if let domain = account.transferDomain {
                guard R25Transfer.region(ofDomain: domain) == account.region,
                      !domain.lowercased().contains("codebuddy.ai") else { throw Failure.unsupported }
            }
            request.setValue(account.uid, forHTTPHeaderField: "X-User-Id")
        }
        return request
    }

    static func request(accountID: String, body: Data) async throws -> URLRequest {
        let account = try await stored(accountID)
        var request = try authorized(account, path: "/v2/chat/completions")
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try chatPayload(body)
        return request
    }

    static func validateEvent(_ event: [String: Any]) throws {
        if let error = event["error"], !(error is NSNull) { throw Failure.unavailable }
        if let type = event["type"] as? String, ["error", "response.failed", "response.error"].contains(type) {
            throw Failure.unavailable
        }
    }

    static func chatPayload(_ data: Data) throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var messages = payload["messages"] as? [[String: Any]], !messages.isEmpty,
              let model = payload["model"] as? String, !model.isEmpty else { throw Failure.invalid }
        payload["stream"] = true
        payload.removeValue(forKey: "stream_options")
        if let max = payload.removeValue(forKey: "max_completion_tokens"), payload["max_tokens"] == nil {
            payload["max_tokens"] = max
        }
        if let choice = payload["tool_choice"] as? [String: Any] {
            guard let function = choice["function"] as? [String: Any],
                  let name = function["name"] as? String, !name.isEmpty else { throw Failure.invalid }
            payload["tool_choice"] = name
        }
        for i in messages.indices {
            let role = messages[i]["role"] as? String
            if role == "developer" { messages[i]["role"] = "system" }
            if role == "assistant", messages[i]["reasoning"] == nil,
               let reasoning = messages[i].removeValue(forKey: "reasoning_content") as? String {
                messages[i]["reasoning"] = reasoning
            }
        }
        payload["messages"] = messages
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static func metadata(_ account: R25Account, path: String, post: Bool = false) async throws -> [String: Any] {
        var query = try authorized(account, path: path)
        query.setValue("application/json", forHTTPHeaderField: "Accept")
        if post {
            query.httpMethod = "POST"
            query.setValue("application/json", forHTTPHeaderField: "Content-Type")
            query.httpBody = Data("{}".utf8)
        }
        let tag = NetworkSessionFactory.tag(forProvider: instanceID(account))
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = NetworkSessionFactory.makeSession(tag: tag, config: config, delegate: NoRedirect())
        defer { session.invalidateAndCancel() }
        let (bytes, reply) = try await session.bytes(for: query)
        guard let response = reply as? HTTPURLResponse else { throw Failure.unavailable }
        switch response.statusCode {
        case 401, 403: throw Failure.rejected
        case 200: break
        default: throw Failure.unavailable
        }
        let cap = 4 * 1024 * 1024
        guard reply.expectedContentLength <= Int64(cap) else { throw Failure.invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < cap else { throw Failure.invalid }
            data.append(byte)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalid }
        return root["data"] as? [String: Any] ?? root["Response"] as? [String: Any] ?? root
    }

    static func catalog(for id: String) async throws -> [LLMModel] {
        let account = try await stored(id)
        return try await catalog(account)
    }

    static func catalog(_ account: R25Account) async throws -> [LLMModel] {
        let payload = try await metadata(account, path: "/v3/config")
        let models = parseModels(payload)
        guard !models.isEmpty else { throw Failure.noModels }
        return models
    }

    static func parseModels(_ payload: [String: Any]) -> [LLMModel] {
        let models = payload["models"] as? [[String: Any]] ?? []
        let agents = payload["agents"] as? [[String: Any]]
        let allowed = agents?.first { $0["name"] as? String == "cli" }?["models"] as? [String]
        let selection = allowed.map { Set($0) }
        var seen = Set<String>()
        func limit(_ raw: Any?) -> Int? {
            guard let value = raw as? Int, (1...100_000_000).contains(value) else { return nil }
            return value
        }
        return models.prefix(2048).compactMap { item -> LLMModel? in
            guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
                  !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  selection?.contains(id) ?? true, seen.insert(id).inserted else { return nil }
            var name = item["name"] as? String ?? id
            if let price = item["credits"] as? String, price.count <= 32, !price.isEmpty {
                name += " · " + price
            }
            let reasoning = item["reasoning"] as? [String: Any]
            var mode: ModelModality = [.textInput, .textOutput]
            if item["supportsImages"] as? Bool == true { mode.insert(.imageInput) }
            var model = LLMModel(id: id, displayName: name, provider: "OpenAI", modalityOverride: mode,
                contextWindow: limit(item["maxInputTokens"]), maxOutputTokens: limit(item["maxOutputTokens"]),
                supportsReasoning: item["supportsReasoning"] as? Bool,
                reasoningEffortValues: reasoning?["supportedEfforts"] as? [String])
            if model.contextWindow != nil { model.limitsReportedByEndpoint = true }
            return model
        }
    }

    static func balance(_ account: R25Account) async throws -> String {
        guard !account.isAPIKey else { return "—" }
        let payload = try await metadata(account, path: "/billing/meter/get-user-resource-summary", post: true)
        return remaining(payload) ?? "—"
    }

    static func remaining(_ payload: [String: Any]) -> String? {
        let groups = payload["CreditGroups"] as? [[String: Any]] ?? []
        let rows = groups.isEmpty ? (payload["Packages"] as? [[String: Any]] ?? []) : groups
        guard !rows.isEmpty else { return nil }
        func amount(_ raw: Any?) -> Double? {
            let value = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap { Double($0) }
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        var sum = 0.0
        for row in rows {
            if let remaining = amount(row["CycleRemainCapacity"]) { sum += remaining }
            else if let total = amount(row["CycleTotalCapacity"]), let used = amount(row["CycleUsedCapacity"]) {
                sum += max(0, total - used)
            } else { return nil }
        }
        guard sum.isFinite else { return nil }
        return sum.formatted(.number.precision(.fractionLength(0...3)))
    }
}
