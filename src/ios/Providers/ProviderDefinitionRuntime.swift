import Foundation
import JavaScriptCore
import CryptoKit

/// Installed JavaScript provider definitions. Definitions are explicitly trusted
/// code: they receive the complete outbound request, including authorization.
final class ProviderDefinitionRuntime {
    static let shared = ProviderDefinitionRuntime()
    private let queue = DispatchQueue(label: "app.minis.provider-definitions", qos: .userInitiated)
    private let defaultsKey = "modelProviderDefinitions.records.v1"
    private let enabledKey = "modelProviderDefinitions.enabled"
    private let logLimit = 120

    struct Definition: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var version: String
        var source: String
        var sha256: String
        var fileName: String
        var enabled: Bool
        var providerIds: [String]
    }
    struct Entry: Codable, Identifiable {
        var id: UUID = UUID()
        var at: Date = Date()
        var providerId: String
        var kind: String
        var message: String
    }
    private struct State: Codable { var definitions: [Definition] = []; var logs: [Entry] = []; var logProviders: [String] = []; var traceProviders: [String] = [] }
    private var state = State()
    private let directory: URL
    private var initialized = false

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = support.appendingPathComponent("ProviderDefinitions", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    private func load() {
        guard !initialized else { return }; initialized = true
        let url = directory.appendingPathComponent("state.json")
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(State.self, from: d) { state = s }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: directory.appendingPathComponent("state.json"), options: .atomic) }
    }
    var isEnabled: Bool { get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true } set { UserDefaults.standard.set(newValue, forKey: enabledKey) } }
    var definitions: [Definition] { queue.sync { load(); return state.definitions } }
    var entries: [Entry] { queue.sync { load(); return Array(state.logs.reversed()) } }
    func isLogging(providerId: String) -> Bool { queue.sync { load(); return state.logProviders.contains(providerId) } }
    func isTracing(providerId: String) -> Bool { queue.sync { load(); return state.traceProviders.contains(providerId) } }
    func setDefinitionEnabled(_ id: String, enabled: Bool) { queue.sync { load(); if let i = state.definitions.firstIndex(where: {$0.id == id}) { state.definitions[i].enabled = enabled; save() } } }
    func setAssociated(_ definitionId: String, providerId: String, associated: Bool) { queue.sync { load(); guard let i = state.definitions.firstIndex(where: {$0.id == definitionId}) else { return }; if associated { if !state.definitions[i].providerIds.contains(providerId) { state.definitions[i].providerIds.append(providerId) } } else { state.definitions[i].providerIds.removeAll{$0 == providerId} }; save() } }
    func setLogging(providerId: String, logs: Bool? = nil, trace: Bool? = nil) { queue.sync { load(); if let logs { state.logProviders.removeAll{$0 == providerId}; if logs { state.logProviders.append(providerId) } }; if let trace { state.traceProviders.removeAll{$0 == providerId}; if trace { state.traceProviders.append(providerId) } }; save() } }
    func clearLogs() { queue.sync { load(); state.logs.removeAll(); save() } }

    @discardableResult func install(source: String, name: String? = nil, sourceLabel: String = "file") throws -> Definition {
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let context = JSContext()!
        context.exceptionHandler = { _, error in _ = error }
        context.evaluateScript(source)
        guard context.exception == nil else { throw NSError(domain: "ProviderDefinition", code: 1, userInfo: [NSLocalizedDescriptionKey: context.exception?.toString() ?? "JavaScript syntax error"]) }
        let id = String(digest.prefix(20))
        let filename = "\(id).js"
        try Data(source.utf8).write(to: directory.appendingPathComponent(filename), options: .atomic)
        let record = Definition(id: id, name: name ?? source.split(separator: "\n").first.map(String.init) ?? "Provider definition", version: "1", source: sourceLabel, sha256: digest, fileName: filename, enabled: true, providerIds: [])
        queue.sync { load(); state.definitions.removeAll{$0.id == id}; state.definitions.append(record); save() }
        return record
    }
    func remove(_ id: String) { queue.sync { load(); guard let d = state.definitions.first(where: {$0.id == id}) else { return }; state.definitions.removeAll{$0.id == id}; try? FileManager.default.removeItem(at: directory.appendingPathComponent(d.fileName)); save() } }

    /// Host contract: `onRequest({url, method, headers, body, providerId})`
    /// can return any subset of {url, method, headers, body}; null/undefined
    /// means no change. Errors abort before sending rather than silently bypass.
    func prepare(_ request: URLRequest, providerId: String?) throws -> URLRequest {
        guard let providerId, isEnabled else { return request }
        return try queue.sync {
            load()
            guard let definition = state.definitions.first(where: {$0.enabled && $0.providerIds.contains(providerId)}) else { return request }
            // `fileName` comes from persisted state: accept only the generated
            // basename so corrupted/tampered state cannot read outside our dir.
            guard !definition.fileName.isEmpty,
                  URL(fileURLWithPath: definition.fileName).lastPathComponent == definition.fileName,
                  definition.fileName != ".", definition.fileName != ".." else {
                throw NSError(domain: "ProviderDefinition", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Installed definition is missing"])
            }
            guard let source = try? String(contentsOf: directory.appendingPathComponent(definition.fileName), encoding: .utf8) else { throw NSError(domain: "ProviderDefinition", code: 2, userInfo: [NSLocalizedDescriptionKey: "Installed definition is missing"]) }
            let context = JSContext()!
            var consoleMessages: [String] = []
            let console: @convention(block) (String) -> Void = { consoleMessages.append(String($0.prefix(500))) }
            context.setObject(console, forKeyedSubscript: "__nativeLog" as NSString)
            context.evaluateScript("var console={log:function(x){__nativeLog(String(x))},warn:function(x){__nativeLog(String(x))},error:function(x){__nativeLog(String(x))}};")
            var thrown: String?
            context.exceptionHandler = { _, error in thrown = error?.toString() }
            context.evaluateScript(source)
            if let thrown { throw NSError(domain: "ProviderDefinition", code: 3, userInfo: [NSLocalizedDescriptionKey: thrown]) }
            guard let fn = context.objectForKeyedSubscript("onRequest"), !fn.isUndefined, !fn.isNull else { return request }
            let headers = request.allHTTPHeaderFields ?? [:]
            let input: [String: Any] = ["url": request.url?.absoluteString ?? "", "method": request.httpMethod ?? "GET", "headers": headers, "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } as Any? ?? NSNull(), "providerId": providerId]
            let result = fn.call(withArguments: [input])
            guard thrown == nil else { throw NSError(domain: "ProviderDefinition", code: 4, userInfo: [NSLocalizedDescriptionKey: thrown ?? "JavaScript error"]) }
            var updated = request
            if let object = result?.toDictionary() as? [String: Any] {
                if let url = object["url"] as? String { guard let parsed = URL(string: url) else { throw NSError(domain: "ProviderDefinition", code: 5, userInfo: [NSLocalizedDescriptionKey: "Definition returned invalid URL"]) }; updated.url = parsed }
                if let method = object["method"] as? String { updated.httpMethod = method }
                if let headers = object["headers"] as? [String: String] { updated.allHTTPHeaderFields = headers }
                if let body = object["body"] as? String { updated.httpBody = Data(body.utf8) }
            }
            if state.logProviders.contains(providerId) || state.traceProviders.contains(providerId) {
                let secrets = headers.filter { ["authorization", "x-api-key", "api-key", "cookie"].contains($0.key.lowercased()) }.map(\.value)
                func redact(_ text: String) -> String { secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "***") } }
                let kind = state.traceProviders.contains(providerId) ? "trace" : "log"
                state.logs.append(Entry(providerId: providerId, kind: kind, message: redact("\(definition.name): \(request.httpMethod ?? "GET") \(request.url?.host ?? "unknown") onRequest; " + consoleMessages.joined(separator: " | "))))
                if state.logs.count > logLimit { state.logs.removeFirst(state.logs.count - logLimit) }; save()
            }
            return updated
        }
    }
}
