import CoreFoundation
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

    enum Failure: LocalizedError, Equatable {
        case missing, expired, rejected, invalid, noModels, unsupported, unavailable
        case badRequest(Int), invalidIdentity, invalidEndpoint
        case requestRefusal(R32Refusal)
        case unauthorized, rateLimited, timedOut, network, cancelled, invalidResponse, catalogUnavailable
        case reasoningOnly, outputLimit, emptyReply, businessFailure, redirect
        var errorDescription: String? { R25Buddy.userMessage(self) }
    }

    /// Never forward an underlying error message, response body, or URL to the UI.
    static func userMessage(_ error: Error) -> String {
        let copy: (String, String)
        switch classify(error) {
        case .missing: copy = ("请先在本机添加 WorkBuddy 账号。", "Add a WorkBuddy account on this device first.")
        case .expired: copy = ("WorkBuddy 授权已过期，请重新授权。", "WorkBuddy authorization expired. Reauthorize the account.")
        case .unauthorized: copy = ("WorkBuddy 未接受授权，请检查账号。", "WorkBuddy did not accept the authorization. Check the account.")
        case .rejected: copy = ("WorkBuddy 拒绝了请求，请检查账号权限和套餐。", "WorkBuddy denied the request. Check the account permissions and plan.")
        case .invalid: copy = ("无法生成请求，请核对模型参数。", "Could not prepare the request. Check model parameters.")
        case .invalidIdentity: copy = ("本机账号标识格式异常，请重新核对导入文件。", "Check the imported account identifier.")
        case .invalidEndpoint: copy = ("无法使用当前服务地址。", "Invalid service endpoint.")
        case .requestRefusal(let reason): copy = reason.copy
        case .badRequest(let status): copy = ("服务不接受此请求（HTTP \(status)），不代表账号已过期。", "The service rejected the request format (HTTP \(status)). This does not indicate an expired account.")
        case .noModels: copy = ("WorkBuddy 未返回可用模型。请保留现有列表或手动添加模型 ID。", "WorkBuddy returned no available models. Keep the current list or enter a model ID manually.")
        case .unsupported: copy = ("此 WorkBuddy 账号的签发区域不受支持。", "The issuing region of this WorkBuddy account is not supported.")
        case .rateLimited: copy = ("WorkBuddy 请求过于频繁，请稍后再试。", "WorkBuddy rate limit reached. Try again later.")
        case .timedOut: copy = ("WorkBuddy 请求超时，请稍后再试。", "The WorkBuddy request timed out. Try again later.")
        case .network: copy = ("无法连接 WorkBuddy，请检查网络连接。", "Could not connect to WorkBuddy. Check the network connection.")
        case .cancelled: copy = ("已取消 WorkBuddy 请求。", "The WorkBuddy request was cancelled.")
        case .invalidResponse: copy = ("WorkBuddy 返回了无法识别的响应。现有模型列表不受影响。", "WorkBuddy returned an unrecognized response. The current model list is unchanged.")
        case .catalogUnavailable: copy = ("WorkBuddy 未提供此账号的模型目录。", "WorkBuddy did not provide a model catalog for this account.")
        case .reasoningOnly: copy = ("WorkBuddy 只返回了思考，没有正文。", "WorkBuddy returned reasoning but no answer.")
        case .outputLimit: copy = ("WorkBuddy 达到输出长度上限，未返回正文。", "WorkBuddy reached the output limit before returning an answer.")
        case .emptyReply: copy = ("WorkBuddy 未返回正文或工具调用。", "WorkBuddy returned neither an answer nor a tool call.")
        case .businessFailure: copy = ("WorkBuddy 报告请求失败。", "WorkBuddy reported that the request failed.")
        case .redirect: copy = ("已阻止 WorkBuddy 请求重定向。", "The WorkBuddy request redirect was blocked.")
        case .unavailable: copy = ("WorkBuddy 服务暂不可用，请稍后再试。", "WorkBuddy is temporarily unavailable. Try again later.")
        }
        return R20UIStrings.text(copy.0, copy.1)
    }

    static func classify(_ error: Error) -> Failure {
        if let known = error as? Failure { return known }
        if error is CancellationError { return .cancelled }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return .unavailable }
        switch URLError.Code(rawValue: ns.code) {
        case .cancelled: return .cancelled
        case .timedOut: return .timedOut
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return .network
        default: return .unavailable
        }
    }

    private static func stored(_ id: String) async throws -> R25Account {
        let accounts = try await R25Vault.shared.accounts()
        guard let account = accounts.first(where: { $0.id == id }) else { throw Failure.missing }
        return account
    }

    static func authorized(_ account: R25Account, path: String) throws -> URLRequest {
        guard R25Account.validToken(account.accessToken) else { throw Failure.unauthorized }
        guard let root = URL(string: base(account.region)),
              let endpoint = URL(string: path, relativeTo: root)?.absoluteURL,
              endpoint.host == root.host, endpoint.scheme == "https", endpoint.port == nil,
              endpoint.user == nil, endpoint.password == nil else { throw Failure.invalidEndpoint }
        if let expiry = account.expiresAt, expiry <= Date() { throw Failure.expired }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + account.accessToken, forHTTPHeaderField: "Authorization")
        if (path == catalogPath || path == "/v2/chat/completions"), account.region == .global, !account.isAPIKey {
            if let org = R25Account.organization(account.enterpriseID) {
                request.setValue(org, forHTTPHeaderField: "X-Enterprise-Id")
                request.setValue(org, forHTTPHeaderField: "X-Tenant-Id")
            }
            if let issuer = account.transferDomain, R25Transfer.region(ofDomain: issuer) == .global {
                let host = issuer.lowercased().replacingOccurrences(of: "https://", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard host == "workbuddy.ai" || host == "www.workbuddy.ai" else { throw Failure.unsupported }
                request.setValue(host, forHTTPHeaderField: "X-Domain")
            }
        }
        if account.isAPIKey {
            request.setValue(account.accessToken, forHTTPHeaderField: "X-API-Key")
            request.setValue("anonymous_" + String(account.accessToken.suffix(8)), forHTTPHeaderField: "X-User-Id")
        } else {
            guard R25Account.validToken(account.uid) else { throw Failure.invalidIdentity }
            if let domain = account.transferDomain {
                guard R25Transfer.region(ofDomain: domain) == account.region,
                      !domain.lowercased().contains("codebuddy.ai") else { throw Failure.unsupported }
            }
            request.setValue(account.uid, forHTTPHeaderField: "X-User-Id")
        }
        return request
    }

    static func request(accountID: String, body: Data, expectedAccount: R25Account? = nil) async throws -> URLRequest {
        let account: R25Account
        do { account = try await stored(accountID) }
        catch Failure.missing where expectedAccount != nil { throw CancellationError() }
        return try chatRequest(account, body: body, expectedAccount: expectedAccount)
    }

    // Shared by fixed-account tests, pooled chats and the local bridge.
    static func chatRequest(_ account: R25Account, body: Data, expectedAccount: R25Account? = nil) throws -> URLRequest {
        if let expectedAccount, !expectedAccount.matchesAuthorization(of: account) { throw CancellationError() }
        var request = try authorized(account, path: "/v2/chat/completions")
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // Request-scoped correlation only. Never transmit a local session ID, account
        // label or device identifier. Metadata and domestic requests are unchanged.
        if account.region == .global {
            for field in ["X-Conversation-ID", "X-Conversation-Request-ID", "X-Conversation-Message-ID"] {
                request.setValue(UUID().uuidString, forHTTPHeaderField: field)
            }
        }
        do {
            request.httpBody = try chatPayload(body, region: account.region)
        } catch {
            if account.region == .global {
                R31BuddyDiagnostics.record(.requestFormat)
                throw Failure.invalid
            }
            throw error
        }
        return request
    }

    static func streamFailure(_ status: Int) -> Failure? {
        if (200..<300).contains(status) { return nil }
        if (300..<400).contains(status) { return .redirect }
        return metadataFailure(status: status)
    }

    static func validateEvent(_ event: [String: Any]) throws {
        let error = event["error"] ?? event["Error"]
        let detail = error as? [String: Any]
        for code in [detail?["code"], detail?["Code"], event["code"], event["statusCode"], event["status"]] {
            if let status = (code as? Int) ?? (code as? String).flatMap(Int.init),
               (400...599).contains(status), let failure = streamFailure(status) {
                throw failure == .unavailable ? Failure.businessFailure : failure
            }
            switch (code as? String)?.lowercased() {
            case "unauthorized", "invalid_api_key", "authfailure": throw Failure.unauthorized
            case "token_expired", "authfailure.tokenexpired": throw Failure.expired
            case "forbidden", "permission_denied": throw Failure.rejected
            case "rate_limit_exceeded": throw Failure.rateLimited
            default: break
            }
        }
        if error.map({ !($0 is NSNull) }) == true || event["success"] as? Bool == false ||
           ["error", "response.failed", "response.error"].contains(event["type"] as? String ?? "") {
            throw Failure.businessFailure
        }
    }

    static func outputFailure(hasText: Bool, hasTools: Bool = false,
                              hasReasoning: Bool, finishReason: String?) -> Failure? {
        if hasText || hasTools || finishReason == "content_filter" { return nil }
        if finishReason == "length" { return .outputLimit }
        return hasReasoning ? .reasoningOnly : .emptyReply
    }

    static func visibleText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let parts = content as? [Any] else { return nil }
        return parts.compactMap { part -> String? in
            guard let block = part as? [String: Any],
                  block["type"] == nil || ["text", "output_text"].contains(block["type"] as? String ?? "") else { return nil }
            return block["text"] as? String ?? (block["text"] as? [String: Any])?["value"] as? String
        }.joined()
    }

    static func chatPayload(_ data: Data, region: R25Region) throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var messages = payload["messages"] as? [[String: Any]], !messages.isEmpty,
              let model = payload["model"] as? String, !model.isEmpty else { throw Failure.invalid }
        payload["stream"] = true
        payload.removeValue(forKey: "stream_options")
        if let max = payload.removeValue(forKey: "max_completion_tokens"), payload["max_tokens"] == nil {
            payload["max_tokens"] = max
        }
        if region == .global {
            try normalizeInternationalToolChoice(&payload)
            if let effort = payload["reasoning_effort"] as? String,
               effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "off",
               internationalModelsRejectingOff.contains(model) {
                payload.removeValue(forKey: "reasoning_effort")
            }
        } else if let choice = payload["tool_choice"] as? [String: Any] {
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
        if region == .global, messages.first?["role"] as? String != "system" {
            messages.insert(["role": "system", "content": "You are a helpful assistant."], at: 0)
        }
        payload["messages"] = messages
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    // Exact wire IDs from the 5.43.14 parameter-compatibility table. Do not
    // infer model names, switch aliases or strip any other effort value.
    private static let internationalModelsRejectingOff: Set<String> = [
        "deepseek-v4.1-flash", "deepseek-v4.1-flash-sg", "deepseek-v4-pro", "primary-model",
        "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gemini-3.5-flash"
    ]

    private static func normalizeInternationalToolChoice(_ payload: inout [String: Any]) throws {
        guard let choice = payload["tool_choice"] else { return }
        let wrapper = choice as? [String: Any]
        let type = wrapper?["type"] as? String ?? choice as? String
        if let mode = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch mode {
            case "none":
                payload.removeValue(forKey: "tool_choice")
                payload.removeValue(forKey: "tools")
                payload.removeValue(forKey: "functions")
                return
            case "auto", "required":
                payload["tool_choice"] = mode
                return
            default: break
            }
        }
        if let wrapped = wrapper {
            let function = wrapped["function"] as? [String: Any]
            let rawName = function?["name"] as? String ?? wrapped["name"] as? String
            guard let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { throw Failure.invalid }
            payload["tool_choice"] = name
        } else if !(choice is String) {
            throw Failure.invalid
        }
    }

    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static let catalogPath = "/v3/config"
    private static let cnLegacyCatalogPath = "/v2/enterprises/personal/models"

    private static func metadataRequest(_ account: R25Account, path: String, post: Bool = false, userAgent: String? = nil) throws -> URLRequest {
        var query = try authorized(account, path: path)
        query.httpMethod = post ? "POST" : "GET"
        if path == catalogPath {
            query.setValue("SaaS", forHTTPHeaderField: "X-Product")
            if account.region == .global {
                // The issuer is data, never an endpoint. Do not forward CN or unverified domains.
                query.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            }
        }
        if let userAgent {
            let trimmed = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
                  !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw Failure.invalid
            }
            query.setValue(trimmed, forHTTPHeaderField: "User-Agent")
        }
        query.setValue("application/json", forHTTPHeaderField: "Accept")
        if post {
            query.setValue("application/json", forHTTPHeaderField: "Content-Type")
            query.httpBody = Data("{}".utf8)
        }
        return query
    }

    private static func metadataFailure(status: Int, isCatalog: Bool = false) -> Failure? {
        switch status {
        case 200: return nil
        case 204 where isCatalog: return .noModels
        case 400, 422: return .badRequest(status)
        case 401: return .unauthorized
        case 403: return .rejected
        case 404 where isCatalog: return .catalogUnavailable
        case 408, 504: return .timedOut
        case 429: return .rateLimited
        default: return .unavailable
        }
    }

    private static func metadata(_ account: R25Account, query: URLRequest) async throws -> (status: Int, body: Data) {
        let tag = NetworkSessionFactory.tag(forProvider: R26Pool.instanceID(account.region))
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = NetworkSessionFactory.makeSession(tag: tag, config: config, delegate: NoRedirect())
        defer { session.invalidateAndCancel() }
        let (bytes, reply) = try await session.bytes(for: query)
        guard let response = reply as? HTTPURLResponse else { throw Failure.unavailable }
        // Never read or forward HTTP error bodies.
        guard response.statusCode == 200 else { return (response.statusCode, Data()) }
        let cap = 4 * 1024 * 1024
        guard reply.expectedContentLength <= Int64(cap) else { throw Failure.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < cap else { throw Failure.invalidResponse }
            data.append(byte)
        }
        return (response.statusCode, data)
    }

    private static func metadataJSON(_ data: Data) throws -> Any {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw Failure.invalidResponse }
        return json
    }

    static func catalog(for id: String) async throws -> [LLMModel] {
        let account: R25Account
        do { account = try await stored(id) }
        catch {
            let failure = classify(error)
            if Task.isCancelled || failure == .cancelled { throw CancellationError() }
            throw failure
        }
        return try await configuredCatalog(account, instance: instanceID(account))
    }

    // Regional screens share a configuration, never a fixed account’s overrides.
    static func catalog(_ account: R25Account) async throws -> [LLMModel] {
        try await configuredCatalog(account, instance: R26Pool.instanceID(account.region))
    }

    @MainActor static func catalogUserAgent(for id: String) -> String? {
        guard let instance = ProviderConfigStore.shared.instance(for: id),
              instance.supportsCustomUserAgent else { return nil }
        return instance.effectiveCustomUserAgent
    }

    private static func configuredCatalog(_ account: R25Account, instance: String) async throws -> [LLMModel] {
        let ua = await catalogUserAgent(for: instance)
        let models = try await catalog(account, userAgent: ua) { try await metadata(account, query: $0) }
        guard await catalogUserAgent(for: instance) == ua else { throw CancellationError() }
        return models
    }

    // Injection seam for offline tests; production always uses the regional metadata transport.
    static func catalog(_ account: R25Account, userAgent: String? = nil,
                        load: (URLRequest) async throws -> (status: Int, body: Data)) async throws -> [LLMModel] {
        func fetch(_ path: String) async throws -> (status: Int, body: Data) {
            try Task.checkCancellation()
            let reply: (status: Int, body: Data)
            do { reply = try await load(metadataRequest(account, path: path, userAgent: userAgent)) }
            catch {
                let failure = classify(error)
                if Task.isCancelled || failure == .cancelled { throw CancellationError() }
                throw failure
            }
            try Task.checkCancellation()
            return reply
        }
        func decode(_ reply: (status: Int, body: Data)) throws -> [LLMModel] {
            if let failure = metadataFailure(status: reply.status, isCatalog: true) { throw failure }
            return try decodeCatalog(reply.body, region: account.region)
        }
        let primary = try await fetch(catalogPath)
        // Only a transport-level request-format mismatch qualifies. Never
        // retry a business denial inside a 200 response or a chat request.
        if account.region == .cn, primary.status == 400 || primary.status == 422 {
            return try decode(await fetch(cnLegacyCatalogPath))
        }
        do { return try decode(primary) }
        catch let failure as Failure where account.region == .cn &&
            (failure == .catalogUnavailable || failure == .invalidResponse) {
            return try decode(await fetch(cnLegacyCatalogPath))
        }
    }

    static func decodeCatalog(_ data: Data, region: R25Region = .cn) throws -> [LLMModel] {
        let models = try catalogModels(metadataJSON(data), region: region)
        guard !models.isEmpty else { throw Failure.noModels }
        return models
    }

    static func parseModels(_ payload: [String: Any]) -> [LLMModel] {
        (try? catalogModels(payload, region: .cn)) ?? []
    }

    private static func validateMetadata(_ payload: [String: Any]) throws {
        func statusFailure(_ code: Any?) -> Failure? {
            guard let status = (code as? Int) ?? (code as? String).flatMap({ Int($0) }),
                  (400...599).contains(status) else { return nil }
            return metadataFailure(status: status)
        }
        // Some 200 responses carry an HTTP-like code in their business envelope.
        // Never treat those explicit failures as an unrecognized directory shape.
        for code in [payload["code"], payload["Code"], payload["status"], payload["statusCode"]] {
            if let failure = statusFailure(code) { throw failure }
        }
        let error = [payload["error"], payload["Error"]].compactMap { $0 }.first { !($0 is NSNull) }
        if let error {
            let detail = error as? [String: Any]
            let code = detail?["code"] ?? detail?["Code"] ?? error
            if let failure = statusFailure(code) { throw failure }
            switch (code as? String)?.lowercased() {
            case "invalid_api_key", "unauthorized", "authfailure": throw Failure.unauthorized
            case "token_expired", "authfailure.tokenexpired": throw Failure.expired
            case "permission_denied", "forbidden", "unauthorizedoperation": throw Failure.rejected
            case "rate_limit_exceeded", "requestlimitexceeded": throw Failure.rateLimited
            default: throw Failure.unavailable
            }
        }
    }

    private static func catalogModels(_ payload: Any, region: R25Region) throws -> [LLMModel] {
        var current: Any = payload
        // Keep outer restrictions when the directory itself lives inside an envelope.
        // If multiple levels declare a CLI allowlist, intersect them below.
        var selection: Set<String>?
        var rows: [Any]?
        for _ in 0..<5 {
            if let list = current as? [Any] { rows = list; break }
            guard let object = current as? [String: Any] else { throw Failure.invalidResponse }
            try validateMetadata(object)
            if let agents = object["agents"] ?? object["Agents"], !(agents is NSNull) {
                guard let entries = agents as? [[String: Any]] else { throw Failure.noModels }
                for entry in entries where (entry["name"] as? String ?? entry["Name"] as? String) == "cli" {
                    guard let ids = (entry["models"] ?? entry["Models"]) as? [String] else { throw Failure.noModels }
                    let allowlist = Set(ids)
                    selection = selection?.intersection(allowlist) ?? allowlist
                }
            }
            if let list = object["models"] ?? object["Models"] {
                rows = list as? [Any]
                break
            }
            guard let nested = [object["data"], object["Response"], object["Data"], object["config"]]
                .compactMap({ $0 }).first(where: { !($0 is NSNull) }) else { throw Failure.invalidResponse }
            current = nested
        }
        guard let models = rows else { throw Failure.invalidResponse }
        var seen = Set<String>()
        func limit(_ raw: Any?) -> Int? {
            if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            guard let value = (raw as? Int) ?? (raw as? String).flatMap({ Int($0) }),
                  (1...100_000_000).contains(value) else { return nil }
            return value
        }
        func safeText(_ raw: Any?, byteLimit: Int) -> String? {
            guard let text = raw as? String, !text.isEmpty, text.utf8.count <= byteLimit,
                  !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return text
        }
        func truth(_ raw: Any?) -> Bool? {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        let parsedModels = models.prefix(2048).compactMap { item -> LLMModel? in
            guard let item = item as? [String: Any], let id = safeText(item["id"], byteLimit: 256),
                  selection?.contains(id) ?? true, seen.insert(id).inserted else { return nil }
            var name = safeText(item["name"], byteLimit: 256) ?? id
            let price = safeText(item["credits"], byteLimit: 32) ?? (item["credits"] as? NSNumber).flatMap {
                CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue >= 0 ? $0.stringValue : nil
            }
            if let price { name += " · " + price }
            let reasoning = item["reasoning"] as? [String: Any]
            let efforts = (reasoning?["supportedEfforts"] as? [Any])?.prefix(16).compactMap { safeText($0, byteLimit: 32) }
                ?? safeText(reasoning?["effort"], byteLimit: 32).map { [$0] }
            var mode: ModelModality = [.textInput, .textOutput]
            if truth(item["supportsImages"]) == true { mode.insert(.imageInput) }
            var model = LLMModel(id: id, displayName: name, provider: "OpenAI", modalityOverride: mode,
                contextWindow: limit(item["maxInputTokens"]), maxOutputTokens: limit(item["maxOutputTokens"]),
                supportsReasoning: truth(item["supportsReasoning"]), reasoningEffortValues: efforts)
            model.subscriptionZeroRate = price.map { isReportedFree($0) }
            if model.contextWindow != nil || model.maxOutputTokens != nil { model.limitsReportedByEndpoint = true }
            return model
        }
        return R32BuddyCatalog.apply(data: payload, to: parsedModels, region: region, now: Date())
    }

    static func balance(_ account: R25Account) async throws -> String {
        guard !account.isAPIKey else { return "—" }
        do {
            let query = try metadataRequest(account, path: "/billing/meter/get-user-resource-summary", post: true)
            let reply = try await metadata(account, query: query)
            try Task.checkCancellation()
            if let failure = metadataFailure(status: reply.status) { throw failure }
            guard let root = try metadataJSON(reply.body) as? [String: Any] else { throw Failure.invalidResponse }
            try validateMetadata(root)
            if let payload = root["data"] as? [String: Any] ?? root["Response"] as? [String: Any] {
                try validateMetadata(payload)
                return remaining(payload) ?? "—"
            }
            return remaining(root) ?? "—"
        } catch {
            let failure = classify(error)
            if Task.isCancelled || failure == .cancelled { throw CancellationError() }
            throw failure
        }
    }

    /// Only a current, numeric zero price qualifies; never infer from a model ID.
    static func isReportedFree(_ price: String) -> Bool {
        price.lowercased().range(of: "^[x×]?0([.]0+)?$", options: .regularExpression) != nil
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
