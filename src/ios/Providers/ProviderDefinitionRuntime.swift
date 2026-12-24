import Foundation
import JavaScriptCore
import CryptoKit

/// Installed JavaScript provider definitions. Definitions are explicitly trusted
/// code: they receive the complete outbound request, including authorization.
///
/// R19.4 concurrency contract:
/// - `state` is guarded by `lock` only, and the lock is held for a few memory
///   operations at a time. It is NEVER held while evaluating JavaScript or
///   encoding/writing `state.json`.
/// - Reads (`snapshot`, `definitions`, `entries`, `isLogging`, `isTracing`) are
///   value snapshots from memory after the one-time load. SwiftUI bodies may
///   call them without waiting on a provider request that is executing JS.
/// - Mutations update the in-memory state under `lock`, then enqueue a snapshot
///   write on the serial `saveQueue` in the same order. Disk writes therefore
///   happen off the caller's thread (the main thread for UI toggles) without
///   reordering the persisted state.
final class ProviderDefinitionRuntime {
    static let shared = ProviderDefinitionRuntime()
    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "app.minis.provider-definitions.save", qos: .utility)
    private let defaultsKey = "modelProviderDefinitions.records.v1"
    private let enabledKey = "modelProviderDefinitions.enabled"
    private let logLimit = 120

    struct Definition: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var version: String
        var source: String
        var sha256: String
        var fileName: String
        var enabled: Bool
        var providerIds: [String]
    }
    struct Entry: Codable, Identifiable, Equatable, Sendable {
        var id: UUID = UUID()
        var at: Date = Date()
        var providerId: String
        var kind: String
        var message: String
    }
    private struct State: Codable, Sendable { var definitions: [Definition] = []; var logs: [Entry] = []; var logProviders: [String] = []; var traceProviders: [String] = [] }
    private var state = State()
    private let directory: URL
    private var initialized = false

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        directory = support.appendingPathComponent("ProviderDefinitions", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Caller must hold `lock`. Reads `state.json` at most once per process.
    private func loadLocked() {
        guard !initialized else { return }; initialized = true
        let url = directory.appendingPathComponent("state.json")
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(State.self, from: d) { state = s }
    }

    /// Caller must hold `lock`. Snapshots the value state and queues the encode +
    /// atomic write on `saveQueue`; the encode/IO never runs under `lock`.
    private func scheduleSaveLocked() {
        let snapshot = state
        let dir = directory
        saveQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: dir.appendingPathComponent("state.json"), options: .atomic)
            }
        }
    }

    var isEnabled: Bool { get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true } set { UserDefaults.standard.set(newValue, forKey: enabledKey) } }

    /// One consistent, lock-brief read for UI refresh (`definitions` + newest-first `entries`).
    func snapshot() -> (definitions: [Definition], entries: [Entry]) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return (state.definitions, Array(state.logs.reversed()))
    }
    var definitions: [Definition] {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return state.definitions
    }
    var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return Array(state.logs.reversed())
    }
    /// Lightweight lookup for the association management subpage.
    func definition(id: String) -> Definition? {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return state.definitions.first { $0.id == id }
    }
    func isLogging(providerId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return state.logProviders.contains(providerId)
    }
    func isTracing(providerId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return state.traceProviders.contains(providerId)
    }
    func setDefinitionEnabled(_ id: String, enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        guard let i = state.definitions.firstIndex(where: { $0.id == id }), state.definitions[i].enabled != enabled else { return }
        state.definitions[i].enabled = enabled
        scheduleSaveLocked()
    }
    func setAssociated(_ definitionId: String, providerId: String, associated: Bool) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        guard let i = state.definitions.firstIndex(where: { $0.id == definitionId }) else { return }
        if associated {
            guard !state.definitions[i].providerIds.contains(providerId) else { return }
            state.definitions[i].providerIds.append(providerId)
        } else {
            guard state.definitions[i].providerIds.contains(providerId) else { return }
            state.definitions[i].providerIds.removeAll { $0 == providerId }
        }
        scheduleSaveLocked()
    }
    func setLogging(providerId: String, logs: Bool? = nil, trace: Bool? = nil) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        var changed = false
        if let logs, state.logProviders.contains(providerId) != logs {
            state.logProviders.removeAll { $0 == providerId }
            if logs { state.logProviders.append(providerId) }
            changed = true
        }
        if let trace, state.traceProviders.contains(providerId) != trace {
            state.traceProviders.removeAll { $0 == providerId }
            if trace { state.traceProviders.append(providerId) }
            changed = true
        }
        if changed { scheduleSaveLocked() }
    }
    func clearLogs() {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        guard !state.logs.isEmpty else { return }
        state.logs.removeAll()
        scheduleSaveLocked()
    }

    @discardableResult func install(source: String, name: String? = nil, sourceLabel: String = "file") throws -> Definition {
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        // R19.4 PROV-SAFETY: validate syntax WITHOUT executing top-level code.
        // `new Function(body)` parses the definition body (where the trusted
        // `function onRequest(...)` declaration lives) and only reports
        // SyntaxError; the returned function is never called, so top-level
        // `while(true)` / side effects cannot run during import.
        let context = JSContext()!
        var syntaxError: String?
        context.exceptionHandler = { _, error in syntaxError = error?.toString() }
        context.evaluateScript("new Function(\(Self.jsStringLiteral(source)))")
        if let error = syntaxError ?? context.exception?.toString() {
            throw NSError(domain: "ProviderDefinition", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        }
        let id = String(digest.prefix(20))
        let filename = "\(id).js"
        try Data(source.utf8).write(to: directory.appendingPathComponent(filename), options: .atomic)
        let record = Definition(id: id, name: name ?? source.split(separator: "\n").first.map(String.init) ?? "Provider definition", version: "1", source: sourceLabel, sha256: digest, fileName: filename, enabled: true, providerIds: [])
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        state.definitions.removeAll { $0.id == id }
        state.definitions.append(record)
        scheduleSaveLocked()
        return record
    }

    /// Serialize arbitrary script text as a JavaScript string literal for the
    /// `new Function(...)` syntax-only compile probe. JSON-style escapes are
    /// valid JS; U+2028/U+2029 are escaped explicitly for older parsers.
    private static func jsStringLiteral(_ source: String) -> String {
        var out = "\""
        for scalar in source.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x2028: out += "\\u2028"
            case 0x2029: out += "\\u2029"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
    func remove(_ id: String) {
        lock.lock()
        loadLocked()
        guard let d = state.definitions.first(where: { $0.id == id }) else { lock.unlock(); return }
        state.definitions.removeAll { $0.id == id }
        scheduleSaveLocked()
        lock.unlock()
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(d.fileName))
    }

    /// Host contract: `onRequest({url, method, headers, body, providerId})`
    /// can return any subset of {url, method, headers, body}; null/undefined
    /// means no change. Errors abort before sending rather than silently bypass.
    ///
    /// R19.4 PROV-SAFETY: every enabled definition associated with this
    /// provider runs as an ordered chain in installation order. Each stage's
    /// output request is the next stage's input; any stage throwing aborts the
    /// whole request or whole request. With exactly one active definition the
    /// observable behaviour is the single-stage behaviour.
    ///
    /// Runs on the provider request path (URLSession / provider worker), not on
    /// the main thread. The definition lookup and logging append take `lock`
    /// briefly; reading scripts, JSContext creation/evaluation and the
    /// `onRequest` calls all happen outside it.
    ///
    /// KNOWN BOUNDARY (R19.4 audit): there is still no hard JS timeout/worker
    /// termination. A hostile `while(true)` in `onRequest` blocks only this
    /// request thread (never `lock`, the main thread, or later request threads),
    /// and the request is neither completed nor aborted until the JS returns.
    func prepare(_ request: URLRequest, providerId: String?) throws -> URLRequest {
        guard let providerId, isEnabled else { return request }
        lock.lock()
        loadLocked()
        let activeDefinitions = state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) }
        let logsEnabled = state.logProviders.contains(providerId)
        let traceEnabled = state.traceProviders.contains(providerId)
        lock.unlock()
        guard !activeDefinitions.isEmpty else { return request }
        var current = request
        var redactor = LogRedactor()
        redactor.absorb(headers: request.allHTTPHeaderFields ?? [:], url: request.url)
        for definition in activeDefinitions {
            if let next = try apply(definition, to: current, providerId: providerId,
                                    logsEnabled: logsEnabled, traceEnabled: traceEnabled,
                                    redactor: &redactor) {
                current = next
            }
        }
        return current
    }

    /// Runs one definition's `onRequest` over `request` and returns the request
    /// for the next stage. `nil` means this definition was concurrently removed
    /// with its script; the chain then continues with `request` unchanged.
    private func apply(_ definition: Definition, to request: URLRequest, providerId: String,
                       logsEnabled: Bool, traceEnabled: Bool,
                       redactor: inout LogRedactor) throws -> URLRequest? {
        // `fileName` comes from persisted state: accept only the generated
        // basename so corrupted/tampered state cannot read outside our dir.
        guard !definition.fileName.isEmpty,
              URL(fileURLWithPath: definition.fileName).lastPathComponent == definition.fileName,
              definition.fileName != ".", definition.fileName != ".." else {
            throw NSError(domain: "ProviderDefinition", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Installed definition is missing"])
        }
        guard let source = try? String(contentsOf: directory.appendingPathComponent(definition.fileName), encoding: .utf8) else {
            // A concurrent `remove` may have deleted the script after our lookup.
            // If the definition is no longer active, bypass it like any other
            // unassociated provider instead of failing the request. A definition
            // that is still installed with its script missing remains an error.
            lock.lock(); loadLocked()
            let stillActive = state.definitions.contains { $0.id == definition.id && $0.enabled && $0.providerIds.contains(providerId) }
            lock.unlock()
            if stillActive { throw NSError(domain: "ProviderDefinition", code: 2, userInfo: [NSLocalizedDescriptionKey: "Installed definition is missing"]) }
            return nil
        }
        redactor.absorb(headers: request.allHTTPHeaderFields ?? [:], url: request.url)
        let context = JSContext()!
        var consoleMessages: [String] = []
        var consoleCharacters = 0
        // R19.4 PROV-SAFETY: bound one invocation's console capture too, not
        // just the persisted ring (120 entries). Max 64 messages, 8000 chars
        // total, 500 chars per message; excess console output is dropped.
        let consoleMessageLimit = 64
        let consoleCharacterLimit = 8_000
        let consoleLineLimit = 500
        let console: @convention(block) (String) -> Void = { line in
            guard consoleMessages.count < consoleMessageLimit,
                  consoleCharacters < consoleCharacterLimit else { return }
            let clipped = String(line.prefix(min(consoleLineLimit, consoleCharacterLimit - consoleCharacters)))
            consoleCharacters += clipped.count
            consoleMessages.append(clipped)
        }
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
        if logsEnabled || traceEnabled {
            // Include both the stage input (which the script could echo) and
            // the stage output (new URL query / headers) in the redaction set.
            redactor.absorb(headers: updated.allHTTPHeaderFields ?? [:], url: updated.url)
            let raw = "\(definition.name): \(request.httpMethod ?? "GET") \(request.url?.host ?? "unknown") onRequest; " + consoleMessages.joined(separator: " | ")
            let entry = Entry(providerId: providerId, kind: traceEnabled ? "trace" : "log", message: redactor.redact(raw))
            lock.lock(); defer { lock.unlock() }
            state.logs.append(entry)
            if state.logs.count > logLimit { state.logs.removeFirst(state.logs.count - logLimit) }
            scheduleSaveLocked()
        }
        return updated
    }

    // MARK: - Log Redaction (R19.4 PROV-SAFETY)

    static func isSensitiveHeaderName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["authorization", "proxy-authorization", "cookie", "set-cookie", "api-key", "apikey",
            "x-api-key", "x-goog-api-key", "authentication", "proxy-authenticate"].contains(n) { return true }
        return ["token", "secret", "password", "passwd", "passphrase", "credential", "api-key", "apikey", "api_key", "cookie"].contains { n.contains($0) }
    }

    static func isSensitiveQueryName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["key", "sig", "signature", "policy", "auth", "authorization", "password", "passwd", "secret", "token"].contains(n) { return true }
        return ["token", "secret", "password", "passwd", "passphrase", "api_key", "apikey", "api-key", "access_key", "private_key", "credential", "signature", "authorization", "session"].contains { n.contains($0) }
    }

    /// Regex fallback for sensitive query parameters in free-form console text:
    /// `?access_token=...`, `&api_key=...`, `&key=...`, `&signature=...`, etc.
    private static let sensitiveQueryRegex = try? NSRegularExpression(
        pattern: "([?&](?:[^=&#\\s]*?(?:token|secret|password|passwd|passphrase|api[_-]?key|apikey|signature|credential|session|authorization)[^=&#\\s]*|key|sig|auth)=)([^&#\\s]*)",
        options: [.caseInsensitive])

    static func redactSensitiveQueryParameters(in text: String) -> String {
        guard let regex = sensitiveQueryRegex, !text.isEmpty else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = text
        // Replace back-to-front so earlier UTF-16 ranges stay valid.
        for match in matches.reversed() where match.numberOfRanges >= 3 {
            guard let valueRange = Range(match.range(at: 2), in: result),
                  !valueRange.isEmpty else { continue }
            result.replaceSubrange(valueRange, with: "***")
        }
        return result
    }

    /// Accumulates literal secrets (sensitive header values/components and
    /// sensitive URL query values) and masks them plus query-shaped leaks.
    private struct LogRedactor {
        private var secrets: Set<String> = []

        mutating func absorb(headers: [String: String], url: URL?) {
            for (name, value) in headers where ProviderDefinitionRuntime.isSensitiveHeaderName(name) {
                addHeaderValue(value)
            }
            if let url { addSensitiveQueryValues(from: url) }
        }

        private mutating func add(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // Literal replacement of 1–2 character values would corrupt ordinary
            // prose; real bearer tokens / API keys / cookies are far longer.
            guard trimmed.count >= 3 else { return }
            secrets.insert(trimmed)
        }

        private mutating func addHeaderValue(_ value: String) {
            add(value)
            let separators = CharacterSet(charactersIn: " \t\r\n,;")
            for rawPart in value.components(separatedBy: separators) {
                let part = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !part.isEmpty else { continue }
                if let eq = part.firstIndex(of: "=") {
                    let rhs = String(part[part.index(after: eq)...])
                    add(rhs)
                    if rhs.count >= 3 { add(part) }
                } else {
                    let lower = part.lowercased()
                    if ["bearer", "basic", "digest", "negotiate", "token"].contains(lower) { continue }
                    add(part)
                }
            }
        }

        private mutating func addSensitiveQueryValues(from url: URL) {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let rawQuery = components.percentEncodedQuery else { return }
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                guard let eq = pair.firstIndex(of: "=") else { continue }
                let rawName = String(pair[..<eq])
                let rawValue = String(pair[pair.index(after: eq)...])
                let decodedName = rawName.removingPercentEncoding ?? rawName
                guard ProviderDefinitionRuntime.isSensitiveQueryName(decodedName), !rawValue.isEmpty else { continue }
                add(rawValue)
                if let decodedValue = rawValue.removingPercentEncoding { add(decodedValue) }
                if rawValue.contains("+") { add(rawValue.replacingOccurrences(of: "+", with: " ")) }
            }
        }

        func redact(_ text: String) -> String {
            var result = text
            for secret in secrets.sorted(by: { $0.count > $1.count }) where !secret.isEmpty {
                result = result.replacingOccurrences(of: secret, with: "***")
            }
            return ProviderDefinitionRuntime.redactSensitiveQueryParameters(in: result)
        }
    }
}
