import Foundation
import JavaScriptCore
import CryptoKit

/// Installed JavaScript provider definitions. Definitions are explicitly trusted
/// code: they receive the complete outbound request, including authorization.
///
/// R19.5 contract (self-defined; Minis Bot's binary did not preserve its JS
/// entry-signature names, so this is NOT claimed byte-compatible with Bot):
/// - `onRequest({url, method, headers, body, providerId})` returns any subset
///   of `{url, method, headers, body}`; `null`/`undefined` means no change.
/// - `onResponse({url, status, headers, body, providerId, streaming:false})`
///   runs once for non-streaming HTTP responses and returns any subset of
///   `{status, headers, body}`; `null`/`undefined` means no change.
/// - `onStreamEvent({providerId, url, status, line})` runs per non-empty SSE
///   line and returns a replacement string or `{line:"..."}`; null/undefined
///   keeps the line. It runs live before the provider's SSE parser.
/// - `fetch(url, options)` is a Promise-based host bridge backed by URLSession
///   (http/https only, ephemeral session, response body capped at 2 MB);
///   hooks may be `async` and `await fetch(...)`.
/// - Multiple enabled definitions linked to one provider run in installation
///   order. Request, response and stream rewrites chain their output into the
///   next definition. Any thrown error/timeout aborts the request (throw
///   semantics; never silently bypass except when no definition is active or a
///   definition was deleted concurrently). With one definition the observable
///   single-stage behaviour is preserved.
///
/// R19.5 execution/safety:
/// - State is guarded by `lock` only; never held while running JavaScript,
///   fetching, encoding or writing state.json. Reads are short memory snapshots;
///   mutations update memory under `lock` and enqueue ordered disk snapshots.
/// - `install` compiles with `new Function(<escaped source>)` and NEVER calls
///   the function, so top-level code/side effects do not execute during import.
/// - Each hook invocation (and install's parse) runs on a dedicated worker
///   thread owning its own JSContext. Loop conditions are instrumented with a
///   deadline tick. At the deadline the tick records a native flag and returns
///   false, so `while(true)` / `for(;;)` exit through their ordinary condition
///   (a user `try/catch` cannot swallow it) and the worker returns code 7.
///   The caller also waits on a semaphore and returns code 7 if the worker
///   fails to stop in time (backstop for un-instrumented native work such as a
///   pathological RegExp or caught infinite recursion).
/// - There is no process-level JS sandbox / memory isolation or interruption of
///   native built-ins (e.g. a pathological RegExp); that remains a known
///   boundary of in-process JavaScriptCore. Dynamic `eval` / `Function` /
///   async / generator constructors are disabled so instrumentation cannot be
///   trivially bypassed.
final class ProviderDefinitionRuntime {
    static let shared = ProviderDefinitionRuntime()
    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "app.minis.provider-definitions.save", qos: .utility)
    private let defaultsKey = "modelProviderDefinitions.records.v1"
    private let enabledKey = "modelProviderDefinitions.enabled"
    /// [R19.7 BOT-OFFICIAL] Last successful async `models(ctx)` result per
    /// provider instance. Static `models = [...]` stays in the definition
    /// record; this cache lets `reconcileDefinitionModels` keep the models
    /// returned by a network-backed definition across launches and only
    /// replace them after the next successful refresh.
    // v1 contained only a provider ID, not enough to attribute a model to a script.
    private let dynamicModelsCacheKey = "modelProviderDefinitions.dynamicModels.v2."
    private var modelEpochs: [String: UInt] = [:]
    private var modelSnapshots: [String: DynamicCache] = [:]
    private let logLimit = 120
    private let maxSourceBytes = 1_000_000
    fileprivate let hookTimeoutSeconds: TimeInterval = 2.0
    fileprivate let chainTimeoutSeconds: TimeInterval = 4.0
    fileprivate let maxResponseBodyBytes = 16 * 1024 * 1024

    /// Test seam: when set, host `fetch` calls this instead of URLSession.
    typealias FetchHandler = ProviderDefinitionFetchHandler
    var fetchHandler: FetchHandler?

    struct Definition: Codable, Identifiable, Equatable, Sendable {
        var id: String
        var name: String
        var version: String
        var source: String
        var sha256: String
        var fileName: String
        var enabled: Bool
        var providerIds: [String]
        // [R19.5 BOT-SHIM] Optional metadata statically extracted from Bot-style
        // `class X extends OpenAIResponsesProvider { static id/name/version/... }`
        // definitions. Optional so older state.json decodes unchanged.
        var botProviderId: String?
        var botClassName: String?
        var botBaseClass: String?
        var botAPIVersion: Int?
        var botFieldsSummary: String?
        var botModelsSummary: String?
        var botRulesCount: Int?
        // [R19.6 BOT-ENGINE] Structured Bot metadata extracted from the script's
        // literal `fields` / `models` / `rules` declarations and instance hook
        // names. All optional so R19.4/R19.5 state.json decodes unchanged; when
        // nil the runtime re-extracts from the installed script on demand.
        var botFields: [BotField]?
        var botModels: [BotModel]?
        var botRules: [BotRule]?
        var botMethods: [String]?
        // [R19.7 BOT-OFFICIAL] Official static declaration surface.
        // `botFormat` is the chunk format a self-answering `Provider` yields
        // (openai-chat / openai-responses / anthropic / gemini); `botCapabilities`
        // is the raw `static capabilities` object (declarative: it may only take
        // a capability away, never add one). All optional so older state.json
        // decodes unchanged.
        var botFormat: String?
        var botCapabilities: BotValue?
        var botHasSend: Bool?
        var botHasModelsMethod: Bool?
        var botHasAuth: Bool?
    }

    // MARK: - Bot Definition Data Model (R19.6)

    /// One value in a Bot definition's declarative metadata (fields/models/rules).
    /// Used both for the static extractor and for rule conditions/actions.
    enum BotValue: Codable, Equatable, Sendable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case null
        case array([BotValue])
        case object([String: BotValue])

        var stringValue: String? {
            switch self {
            case .string(let s): return s
            case .number(let n): return n.rounded() == n ? String(Int(n)) : String(n)
            case .bool(let b): return b ? "true" : "false"
            default: return nil
            }
        }
        var intValue: Int? {
            switch self {
            case .number(let n): return Int(n)
            case .string(let s): return Int(s)
            default: return nil
            }
        }
        var boolValue: Bool? {
            switch self {
            case .bool(let b): return b
            case .number(let n): return n != 0
            case .string(let s):
                switch s.lowercased() {
                case "true", "1", "yes", "on": return true
                case "false", "0", "no", "off": return false
                default: return nil
                }
            default: return nil
            }
        }
        var objectValue: [String: BotValue]? {
            if case .object(let o) = self { return o }
            return nil
        }
        var arrayValue: [BotValue]? {
            if case .array(let a) = self { return a }
            return nil
        }
        /// Bridge back to Foundation for JSONSerialization / JS bridging.
        var anyValue: Any {
            switch self {
            case .string(let s): return s
            case .number(let n): return n
            case .bool(let b): return b
            case .null: return NSNull()
            case .array(let a): return a.map(\.anyValue)
            case .object(let o): return o.mapValues(\.anyValue)
            }
        }
        static func from(_ any: Any?) -> BotValue? {
            guard let any else { return nil }
            if any is NSNull { return .null }
            if let s = any as? String { return .string(s) }
            if let b = any as? Bool { return .bool(b) }
            if let n = any as? NSNumber {
                // Distinguish CFBoolean from numeric NSNumber.
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
                return .number(n.doubleValue)
            }
            if let a = any as? [Any] { return .array(a.compactMap { from($0) }) }
            if let o = any as? [String: Any] {
                var out: [String: BotValue] = [:]
                for (k, v) in o { if let value = from(v) { out[k] = value } }
                return .object(out)
            }
            return nil
        }
    }

    struct BotFieldOption: Codable, Equatable, Sendable {
        var value: String
        var label: String?
    }

    /// Declarative configuration field from a Bot class's `static fields = [...]`.
    /// Supported types (normalized): secret, text, select, textarea, url, number, boolean.
    struct BotField: Codable, Equatable, Sendable {
        var key: String
        var type: String
        var label: String?
        var defaultValue: String?
        var options: [BotFieldOption]
        var placeholder: String?
        var help: String?
        var required: Bool

        var displayLabel: String {
            if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty { return label }
            return key
        }
        var isSecret: Bool { type == "secret" }
        var isBoolean: Bool { type == "boolean" }
        var isNumber: Bool { type == "number" }
        var isSelect: Bool { type == "select" && !options.isEmpty }
    }

    /// Declarative model from `models = [...]` (instance or static property).
    struct BotModel: Codable, Equatable, Sendable {
        var id: String
        var name: String?
        var contextWindow: Int?
        var maxOutputTokens: Int?
        var supportsReasoning: Bool?
        var supportsVision: Bool?
        var provider: String?
        /// [R19.7 BOT-OFFICIAL] Raw per-model `capabilities` object. Declarative
        /// only; merged over the class-level `static capabilities` when read.
        var capabilities: BotValue?
    }

    /// [R19.7 BOT-OFFICIAL] Capability downgrade for one model, derived from a
    /// definition's `static capabilities` (class-level) and the model's own
    /// `capabilities`. A definition may only *take a capability away* — the app
    /// never enables something the provider did not declare — so this is a
    /// deny-list, not a feature toggle.
    struct BotCapabilityOverrides: Equatable, Sendable {
        /// Tools that must not be offered (official example: `tools.web_search`).
        var disabledTools: Set<String> = []
        /// True when *all* tools are refused (`tools: false`).
        var disablesAllTools: Bool = false
        /// User-facing reason shown when a denied tool is requested.
        var reasons: [String: String] = [:]
        var imageInputDenied: Bool = false
        var imageOutputDenied: Bool = false
        var thinkingDenied: Bool = false

        var isEmpty: Bool {
            disabledTools.isEmpty && !disablesAllTools && !imageInputDenied
                && !imageOutputDenied && !thinkingDenied
        }

        /// Human-readable `notAvailable` lines (localized reason the model and
        /// the user see), one per denied capability.
        func notAvailableLines() -> [String] {
            var lines: [String] = []
            for tool in disabledTools.sorted() {
                let reason = reasons[tool] ?? ""
                lines.append(reason.isEmpty ? "\(tool)" : "\(tool): \(reason)")
            }
            if disablesAllTools { lines.append("tools") }
            if imageInputDenied { lines.append("imageInput") }
            if imageOutputDenied { lines.append("imageOutput") }
            if thinkingDenied { lines.append("thinking") }
            return lines
        }
    }

    /// Declarative request rule from `rules = [...]`. Coexists with flat hooks.
    /// - `when`: optional condition object. Keys: `model` (glob or glob array),
    ///   `providerId` (string/array), `url` (glob), `method` (string/array),
    ///   `stream` (bool), `headers` (name→glob), `body` (dotted path→value/glob).
    ///   All present keys must match; an absent/empty `when` matches everything.
    ///   [R19.7 BOT-OFFICIAL] also `hasTools`, `hasImages`, `isAgentLoop`
    ///   (bools), `thinking` (string/array), and `config.<field>` (value/glob).
    /// - `default`: body fields applied only when missing/null in the JSON body.
    /// - `set`: body fields always overwritten (dotted paths supported).
    /// - `remove`: dotted body paths deleted.
    /// - `rename`: `{oldPath: newPath}` — value moved, old path removed. Applied
    ///   after `set`/`default` and before `remove`; a missing old path is a no-op.
    /// - `headers`: header name → string value, or null to remove the header.
    /// - `stop`: true stops evaluating later rules of the same definition.
    struct BotRule: Codable, Equatable, Sendable {
        var when: BotValue?
        var defaults: [String: BotValue]?
        var set: [String: BotValue]?
        var rename: [String: String]?
        var remove: [String]?
        var headers: [String: BotValue]?
        var stop: Bool?

        enum CodingKeys: String, CodingKey {
            case when, defaults = "default", set, rename, remove, headers, stop
        }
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

    /// One consistent non-streaming response rewrite.
    struct ResponseMutation {
        var statusCode: Int
        var headers: [String: String]
        var body: Data
        var url: URL?
    }

    init(directory customDirectory: URL? = nil) {
        if let customDirectory {
            directory = customDirectory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            directory = support.appendingPathComponent("ProviderDefinitions", isDirectory: true)
        }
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

    /// [R19.5 BOT-SHIM] Bot `headers(headers, ctx)` reads `ctx.config`. This is
    /// the R19.5 signature kept for source-contract stability: it reads optional
    /// UserDefaults entries (`modelProviderDefinition.config.<id>` /
    /// `providerDefinition.config.<id>`, JSON Data/String or dictionary) and
    /// otherwise an empty object. R19.6 adds field defaults + typed coercion in
    /// the overload below. It never executes definition code.
    static func botConfig(for definition: Definition) -> [String: Any] {
        botConfig(for: definition, fields: definition.botFields ?? [])
    }

    /// [R19.6 BOT-ENGINE] Effective `ctx.config`: field defaults overlaid by the
    /// persisted config values (highest precedence: `modelProviderDefinition.config.<definition.id>`,
    /// then `<botProviderId>`, then the legacy `providerDefinition.config.*`
    /// keys). Values are coerced to the field's declared type (number → Double,
    /// boolean → Bool) so scripts can use `ctx.config.region` / `ctx.config.timeout`
    /// naturally.
    static func botConfig(for definition: Definition, fields: [BotField]) -> [String: Any] {
        let types = Dictionary(fields.map { ($0.key, $0.type) }, uniquingKeysWith: { a, _ in a })
        func coerce(_ value: Any, key: String) -> Any {
            switch types[key] {
            case "number":
                if let n = value as? NSNumber, !(value is String) { return n.doubleValue }
                if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return d }
            case "boolean":
                if let b = value as? Bool { return b }
                if let n = value as? NSNumber { return n.boolValue }
                if let s = value as? String {
                    switch s.lowercased() {
                    case "true", "1", "yes", "on": return true
                    case "false", "0", "no", "off": return false
                    default: break
                    }
                }
            default:
                if let s = value as? String { return s }
                if let n = value as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
                    return n.doubleValue.rounded() == n.doubleValue ? String(n.intValue) : String(n.doubleValue)
                }
            }
            return value
        }
        var result: [String: Any] = [:]
        for field in fields {
            if let raw = field.defaultValue {
                let value: Any
                if field.isBoolean { value = (raw.lowercased() == "true" || raw == "1") }
                else if field.isNumber, let d = Double(raw) { value = d }
                else { value = raw }
                result[field.key] = coerce(value, key: field.key)
            }
        }
        let defaults = UserDefaults.standard
        var ids: [String] = [definition.id]
        if let providerId = definition.botProviderId, !providerId.isEmpty, providerId != definition.id {
            ids.append(providerId)
        }
        // Lowest → highest precedence: legacy prefix for both ids, then the
        // Bot provider id, then this installation's own definition id.
        var readOrder: [(String, String)] = ids.map { ("providerDefinition.config.", $0) }
            + ids.map { ("modelProviderDefinition.config.", $0) }
        if let ownIndex = readOrder.firstIndex(where: { $0.0 == "modelProviderDefinition.config." && $0.1 == definition.id }) {
            let own = readOrder.remove(at: ownIndex)
            readOrder.append(own)
        }
        for (prefix, id) in readOrder {
            let key = prefix + id
            var object: [String: Any]?
            if let data = defaults.data(forKey: key),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                object = parsed
            } else if let string = defaults.string(forKey: key),
                      let data = string.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                object = parsed
            } else if let dictionary = defaults.dictionary(forKey: key) {
                object = dictionary
            }
            if let object {
                for (k, v) in object { result[k] = coerce(v, key: k) }
            }
        }
        return result
    }

    /// [R19.6 BOT-ENGINE] Persist the configuration form's values as JSON Data
    /// under `modelProviderDefinition.config.<definition.id>` (and mirror to the
    /// Bot provider id key when different, so both legacy and current readers
    /// resolve the same values). Only declared field keys are written; unknown
    /// keys are dropped. Returns the normalized dictionary that was stored.
    @discardableResult
    static func saveBotConfig(_ values: [String: String], for definition: Definition,
                              fields: [BotField]? = nil) -> [String: String] {
        var stored: [String: String] = [:]
        let declared = fields ?? definition.botFields ?? []
        for field in declared {
            if let value = values[field.key] { stored[field.key] = value }
        }
        // Keep any previously stored keys not declared in the static field list
        // (e.g. dynamic fields) instead of silently erasing them.
        if let data = UserDefaults.standard.data(forKey: "modelProviderDefinition.config.\(definition.id)"),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (k, v) in existing where stored[k] == nil {
                if let s = v as? String { stored[k] = s }
                else if let n = v as? NSNumber {
                    stored[k] = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
                }
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: stored, options: [.sortedKeys]) {
            UserDefaults.standard.set(data, forKey: "modelProviderDefinition.config.\(definition.id)")
            if let botId = definition.botProviderId, !botId.isEmpty, botId != definition.id {
                UserDefaults.standard.set(data, forKey: "modelProviderDefinition.config.\(botId)")
            }
            UserDefaults.standard.set(UUID().uuidString, forKey: "modelProviderDefinition.revision.\(definition.id)")
        }
        return stored
    }

    /// [R19.6 BOT-ENGINE] Fields for the config form. Uses the structured copy
    /// persisted at install; falls back to re-extracting from the installed
    /// script for definitions installed by R19.4/R19.5 (old state.json).
    func botFields(for definition: Definition) -> [BotField] {
        if let fields = definition.botFields { return fields }
        guard let source = sourceText(for: definition) else { return [] }
        return Self.extractBotMetadata(from: source)?.fields ?? []
    }

    /// [R19.6 BOT-ENGINE] Rules for one definition, with the same old-state
    /// fallback as `botFields(for:)`.
    func botRules(for definition: Definition) -> [BotRule] {
        if let rules = definition.botRules { return rules }
        guard let source = sourceText(for: definition) else { return [] }
        return Self.extractBotMetadata(from: source)?.rules ?? []
    }

    /// [R19.6 BOT-ENGINE] Union of models declared by every enabled definition
    /// associated with `providerId`, in installation order, de-duplicated by
    /// model id (first definition wins). Used by ProviderConfigStore to surface
    /// Bot-provided models in the model list/picker/routing.
    func botModels(for providerId: String) -> [BotModel] {
        guard isEnabled else { return [] }
        let active = activeState(providerId: providerId).definitions
        var seen = Set<String>()
        var result: [BotModel] = []
        for definition in active {
            let models = definition.botModels ?? sourceText(for: definition)
                .flatMap { Self.extractBotMetadata(from: $0)?.models } ?? []
            for model in models where seen.insert(model.id).inserted {
                result.append(model)
            }
        }
        if !active.isEmpty {
            for model in cachedDynamicModels(providerId: providerId, active: active) where seen.insert(model.id).inserted {
                result.append(model)
            }
        }
        return result
    }

    private struct DynamicCache: Codable, Sendable {
        let scope: [String]
        let models: [BotModel]
    }

    private static func modelScope(_ active: [Definition]) -> [String] {
        active.flatMap { d -> [String] in
            [d.id, d.sha256, d.version,
             UserDefaults.standard.string(forKey: "modelProviderDefinition.revision.\(d.id)") ?? ""]
        }
    }

    private func cachedDynamicModels(providerId: String, active: [Definition]) -> [BotModel] {
        guard !active.isEmpty else { return [] }
        let scope = Self.modelScope(active)
        lock.lock(); defer { lock.unlock() }
        if modelSnapshots[providerId] == nil,
           let data = UserDefaults.standard.data(forKey: dynamicModelsCacheKey + providerId) {
            modelSnapshots[providerId] = try? JSONDecoder().decode(DynamicCache.self, from: data)
        }
        guard let snapshot = modelSnapshots[providerId], snapshot.scope == scope else { return [] }
        return snapshot.models
    }

    private func invalidateModelsLocked(_ providerId: String) {
        modelEpochs[providerId, default: 0] &+= 1
        modelSnapshots.removeValue(forKey: providerId)
        UserDefaults.standard.removeObject(forKey: dynamicModelsCacheKey + providerId)
    }

    // MARK: - [R19.7 BOT-OFFICIAL] Capability downgrades

    /// Effective capability overrides for one definition+model. Merges the
    /// class-level `static capabilities` with the model's own `capabilities`
    /// (model entries win). Never enables a capability — only denies.
    func capabilityOverrides(for definition: Definition, model: BotModel?) -> BotCapabilityOverrides {
        // R19.7 persisted botHasModelsMethod even when false. With that
        // metadata present, nil capabilities means no limits, not a reason to
        // read and reparse a script on each makeAgentTools call.
        let classCaps = definition.botCapabilities ?? (definition.botHasModelsMethod == nil
            ? sourceText(for: definition).flatMap { Self.extractBotMetadata(from: $0)?.capabilities }
            : nil)
        var overrides = Self.parseCapabilities(classCaps)
        if let modelCaps = model?.capabilities {
            let merged = Self.parseCapabilities(modelCaps)
            overrides = Self.mergeCapabilities(base: overrides, extra: merged)
        }
        return overrides
    }

    /// Aggregate capability overrides for every enabled definition linked to a
    /// provider, unioned by model id (a model is denied if any linked definition
    /// denies it). Used by the model picker / tool registration to stop offering
    /// a tool the provider cannot answer.
    func capabilityOverrides(for providerId: String) -> [String: BotCapabilityOverrides] {
        guard isEnabled else { return [:] }
        let active = activeState(providerId: providerId).definitions
        var out: [String: BotCapabilityOverrides] = [:]
        var classWide = BotCapabilityOverrides()
        for definition in active {
            let models = definition.botModels ?? sourceText(for: definition)
                .flatMap { Self.extractBotMetadata(from: $0)?.models } ?? []
            // Class-level caps apply to every model this definition serves.
            let classOverrides = capabilityOverrides(for: definition, model: nil)
            classWide = Self.mergeCapabilities(base: classWide, extra: classOverrides)
            for model in models {
                let perModel = Self.mergeCapabilities(base: classOverrides,
                                                      extra: Self.parseCapabilities(model.capabilities))
                out[model.id] = Self.mergeCapabilities(base: out[model.id] ?? BotCapabilityOverrides(),
                                                       extra: perModel)
            }
        }
        for model in cachedDynamicModels(providerId: providerId, active: active) where model.capabilities != nil {
            out[model.id] = Self.mergeCapabilities(base: out[model.id] ?? BotCapabilityOverrides(),
                                                   extra: Self.parseCapabilities(model.capabilities))
        }
        if classWide != BotCapabilityOverrides() { out["*"] = classWide }
        return out
    }

    /// Effective deny-only capabilities for the concrete model a provider
    /// request is about to send. Class-level capabilities apply even when a
    /// definition's `models(ctx)` list is dynamic and therefore not present in
    /// the persisted definition record.
    func effectiveCapabilityOverrides(forProvider providerId: String, modelId: String?) -> BotCapabilityOverrides {
        let all = capabilityOverrides(for: providerId)
        var result = all["*"] ?? BotCapabilityOverrides()
        if let modelId, let perModel = all[modelId] {
            result = Self.mergeCapabilities(base: result, extra: perModel)
        }
        return result
    }

    /// Parses a `capabilities` object value into deny-only overrides.
    static func parseCapabilities(_ value: BotValue?) -> BotCapabilityOverrides {
        var overrides = BotCapabilityOverrides()
        guard let object = value?.objectValue else { return overrides }
        func reason(_ v: BotValue?) -> String? {
            if case .object(let o)? = v { return o["reason"]?.stringValue }
            return nil
        }
        for (key, entry) in object {
            switch key {
            case "tools":
                if case .bool(false) = entry { overrides.disablesAllTools = true }
                else if case .bool(true) = entry { /* tools allowed */ }
                else if let tools = entry.objectValue {
                    for (tool, spec) in tools {
                        switch spec {
                        case .bool(false):
                            overrides.disabledTools.insert(tool)
                        case .bool(true):
                            break
                        case .object:
                            overrides.disabledTools.insert(tool)
                            if let r = reason(spec) { overrides.reasons[tool] = r }
                        default:
                            break
                        }
                    }
                }
            case "imageInput":
                if Self.denies(entry) { overrides.imageInputDenied = true }
            case "imageOutput":
                if Self.denies(entry) { overrides.imageOutputDenied = true }
            case "thinking":
                if Self.denies(entry) { overrides.thinkingDenied = true }
            default:
                break
            }
        }
        return overrides
    }

    private static func denies(_ entry: BotValue) -> Bool {
        switch entry {
        case .bool(false): return true
        case .object: return true   // an object carries a reason ⇒ denied
        default: return false
        }
    }

    static func mergeCapabilities(base: BotCapabilityOverrides,
                                  extra: BotCapabilityOverrides) -> BotCapabilityOverrides {
        var out = base
        out.disabledTools.formUnion(extra.disabledTools)
        out.disablesAllTools = base.disablesAllTools || extra.disablesAllTools
        out.reasons.merge(extra.reasons) { _, new in new }
        out.imageInputDenied = base.imageInputDenied || extra.imageInputDenied
        out.imageOutputDenied = base.imageOutputDenied || extra.imageOutputDenied
        out.thinkingDenied = base.thinkingDenied || extra.thinkingDenied
        return out
    }

    /// Models declared by one installed definition (all records, regardless
    /// of association). Used by the Bot configuration inspector; old records
    /// without structured metadata fall back to the installed script text.
    func botModels(for definition: Definition) -> [BotModel] {
        if let models = definition.botModels { return models }
        guard let source = sourceText(for: definition) else { return [] }
        return Self.extractBotMetadata(from: source)?.models ?? []
    }

    // MARK: - [R19.7 BOT-OFFICIAL] Dynamic models() and Provider.send()

    /// Result of running a definition's own `models(ctx)`.
    struct DynamicModelsResult: Sendable {
        var models: [BotModel]
        var definitionName: String
    }

    struct PreparedModels: Sendable {
        fileprivate let providerId: String
        fileprivate let epoch: UInt
        fileprivate let scope: [String]
        fileprivate let data: Data
        let results: [DynamicModelsResult]
    }

    // Production refresh stages JS results until the caller validates its own
    // configuration/auth epoch. Synchronous consumers retain the original API.
    func fetchDynamicModels(providerId: String) throws -> [DynamicModelsResult] {
        guard let staged = try prepareDynamicModels(providerId: providerId) else { return [] }
        guard commitDynamicModels(staged) else { throw CancellationError() }
        return staged.results
    }

    @discardableResult
    func commitDynamicModels(_ staged: PreparedModels) -> Bool {
        let providerId = staged.providerId
        lock.lock(); defer { lock.unlock() }
        let current = state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) }
        guard !Task.isCancelled, isEnabled, modelEpochs[providerId, default: 0] == staged.epoch,
              Self.modelScope(current) == staged.scope else { return false }
        modelEpochs[providerId, default: 0] &+= 1
        modelSnapshots[providerId] = DynamicCache(scope: staged.scope, models: staged.results.flatMap(\.models))
        UserDefaults.standard.set(staged.data, forKey: dynamicModelsCacheKey + providerId)
        return true
    }

    /// Runs `async models(ctx)` for every enabled definition linked to
    /// `providerId` and merges the results (declaration order, de-duped by id).
    /// Definitions without a `models` method contribute nothing here — their
    /// static `models` data is already surfaced by `botModels(for:)`.
    /// Throws when a definition's models() fails, so a provider whose model
    /// list cannot be resolved is visible instead of silently empty.
    func prepareDynamicModels(providerId: String) throws -> PreparedModels? {
        guard isEnabled else { return nil }
        lock.lock()
        loadLocked()
        let active = state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) }
        guard !active.isEmpty else { lock.unlock(); return nil }
        modelEpochs[providerId, default: 0] &+= 1
        let epoch = modelEpochs[providerId, default: 0]
        lock.unlock()
        let scope = Self.modelScope(active)
        var results: [DynamicModelsResult] = []
        var seen = Set<String>()
        let overallDeadline = Date().addingTimeInterval(chainTimeoutSeconds)
        for definition in active {
            let deadline = min(overallDeadline, Date().addingTimeInterval(hookTimeoutSeconds))
            guard deadline.timeIntervalSinceNow > 0.05 else {
                throw Self.timeoutError("models \(definition.name)")
            }
            guard let source = try loadSource(for: definition, providerId: providerId) else { continue }
            let executor = DefinitionJSExecutor(definition: definition, source: source,
                                                fetchHandler: fetchHandler,
                                                startupTimeout: max(0.05, deadline.timeIntervalSinceNow))
            defer { executor.close() }
            try executor.start(timeout: max(0.05, deadline.timeIntervalSinceNow))
            guard let models = try executor.performModels(providerId: providerId, deadline: deadline) else { continue }
            var fresh: [BotModel] = []
            for model in models where seen.insert(model.id).inserted { fresh.append(model) }
            if !fresh.isEmpty {
                results.append(DynamicModelsResult(models: fresh, definitionName: definition.name))
            }
        }
        // Only a successful pass reaches here; failed throws above keep the
        // previous known-good list. Definitions without models(ctx) produce an
        // empty list and clear stale dynamic entries for this provider.
        let data = try JSONEncoder().encode(DynamicCache(scope: scope, models: results.flatMap(\.models)))
        return PreparedModels(providerId: providerId, epoch: epoch, scope: scope, data: data, results: results)
    }

    /// A self-answered response: the definition produced the complete payload
    /// in its declared `static format` instead of the app calling the provider.
    struct BotSendResult {
        var format: String
        /// One entry per yielded chunk; for a non-streaming answer exactly one
        /// entry holds the complete response object.
        var chunks: [BotValue]
        var definitionName: String
    }

    /// Runs a definition's own `async *send(req, ctx)`. Returns nil when the
    /// linked definition does not implement `send` (the app then performs its
    /// normal HTTP request). Only the first definition with `send` answers.
    func sendViaDefinition(providerId: String, request: URLRequest,
                           model: String?) throws -> BotSendResult? {
        guard isEnabled else { return nil }
        let active = activeState(providerId: providerId).definitions
        guard !active.isEmpty else { return nil }
        let overallDeadline = Date().addingTimeInterval(chainTimeoutSeconds)
        for definition in active {
            guard let source = try loadSource(for: definition, providerId: providerId) else { continue }
            let crop = Self.extractBotMetadata(from: source)
            let hasSend = definition.botHasSend ?? crop?.hasSend ?? false
            guard hasSend else { continue }
            let deadline = min(overallDeadline, Date().addingTimeInterval(hookTimeoutSeconds))
            guard deadline.timeIntervalSinceNow > 0.05 else {
                throw Self.timeoutError("send \(definition.name)")
            }
            let executor = DefinitionJSExecutor(definition: definition, source: source,
                                                fetchHandler: fetchHandler,
                                                startupTimeout: max(0.05, deadline.timeIntervalSinceNow))
            defer { executor.close() }
            try executor.start(timeout: max(0.05, deadline.timeIntervalSinceNow))
            guard let result = try executor.performSend(request: request, providerId: providerId,
                                                       model: model, deadline: deadline) else { continue }
            return BotSendResult(format: result.format, chunks: result.chunks,
                                 definitionName: definition.name)
        }
        return nil
    }

    /// Reads the installed script text for a definition (nil when the record is
    /// missing or the file name is not a plain file name). Never executes code.
    private func sourceText(for definition: Definition) -> String? {
        let name = definition.fileName
        guard !name.isEmpty, URL(fileURLWithPath: name).lastPathComponent == name,
              name != ".", name != ".." else { return nil }
        return try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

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
        for providerId in state.definitions[i].providerIds { invalidateModelsLocked(providerId) }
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
        invalidateModelsLocked(providerId)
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
        guard source.utf8.count <= maxSourceBytes else {
            throw NSError(domain: "ProviderDefinition", code: 8, userInfo: [NSLocalizedDescriptionKey: pdLocalized("Definition source is too large (limit 1 MB)")])
        }
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        // R19.4/R19.5 PROV-SAFETY: validate syntax WITHOUT executing top-level
        // code. `new Function(body)` parses the definition body and only reports
        // SyntaxError; the returned function is never called.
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
        let bot = Self.extractBotMetadata(from: source)
        let displayName = bot?.displayName ?? name ?? source.split(separator: "\n").first.map(String.init) ?? "Provider definition"
        let record = Definition(id: id, name: displayName, version: bot?.version ?? "1", source: sourceLabel,
                                sha256: digest, fileName: filename, enabled: true, providerIds: [],
                                botProviderId: bot?.providerId, botClassName: bot?.className,
                                botBaseClass: bot?.baseClass, botAPIVersion: bot?.apiVersion,
                                botFieldsSummary: bot?.fieldsSummary,
                                botModelsSummary: bot?.modelsSummary, botRulesCount: bot?.rulesCount,
                                 botFields: bot?.fields, botModels: bot?.models ?? [],
                                botRules: bot?.rules, botMethods: bot?.methods,
                                botFormat: bot?.format, botCapabilities: bot?.capabilities,
                                 botHasSend: bot?.hasSend, botHasModelsMethod: bot?.hasModelsMethod ?? false,
                                botHasAuth: bot?.hasAuth)
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        for providerId in state.definitions.first(where: { $0.id == id })?.providerIds ?? [] {
            invalidateModelsLocked(providerId)
        }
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

    // MARK: - Bot Class Metadata (static extraction only; never executes source)

    private struct BotMetadata {
        let className: String
        let baseClass: String?
        let providerId: String?
        let displayName: String?
        let version: String?
        let apiVersion: Int?
        let fieldsSummary: String?
        let modelsSummary: String?
        let rulesCount: Int?
        let fields: [BotField]
        let models: [BotModel]
        let rules: [BotRule]
        let methods: [String]
        let format: String?
        let capabilities: BotValue?
        let hasSend: Bool
        let hasModelsMethod: Bool
        let hasAuth: Bool
    }

    private static func extractBotMetadata(from source: String) -> BotMetadata? {
        guard source.contains("registerProvider"), source.contains("class") else { return nil }
        let ns = source as NSString
        guard let classRegex = try? NSRegularExpression(
            pattern: #"class\s+([A-Za-z_$][A-Za-z0-9_$]*)(?:\s+extends\s+([A-Za-z_$][A-Za-z0-9_$]*))?\s*\{"#) else { return nil }
        let full = NSRange(location: 0, length: ns.length)
        for match in classRegex.matches(in: source, options: [], range: full) {
            let open = match.range.location + match.range.length - 1
            guard let close = Self.matchingDelimiter(in: ns, open: open, openChar: 0x7B, closeChar: 0x7D) else { continue }
            let body = ns.substring(with: NSRange(location: open + 1, length: close - open - 1))
            let props = Self.extractStaticProperties(from: body)
            let className = ns.substring(with: match.range(at: 1))
            let baseRange = match.range(at: 2)
            let base = baseRange.location == NSNotFound ? nil : ns.substring(with: baseRange)
            let providerId = props["id"]
            let displayName = props["name"]
            let version = props["version"]
            let api = props["api"].flatMap { Double($0) }.map { Int($0) }
            guard providerId != nil || displayName != nil || version != nil || base != nil else { continue }
            let rulesCount = Self.extractRulesCount(from: body)
            // [R19.6 BOT-ENGINE] Structured literal extraction. This is purely
            // textual: install still never executes definition code. Dynamic
            // (computed) fields/models/rules are outside the static contract.
            let fieldsValue = Self.extractBotValue(in: body, propertyPattern: #"(?:static\s+)?fields\s*=\s*\["#)
            let modelsValue = Self.extractBotValue(in: body, propertyPattern: #"(?:static\s+)?models\s*=\s*\["#)
            let rulesValue = Self.extractBotValue(in: body, propertyPattern: #"(?:static\s+)?rules\s*=\s*\["#)
            let fields = Self.parseBotFields(fieldsValue)
            let models = Self.parseBotModels(modelsValue)
            let rules = Self.parseBotRules(rulesValue)
            // [R19.7 BOT-OFFICIAL] Static declaration surface. `format` and
            // `capabilities` are literal-only (same static contract as
            // fields/models/rules); method presence is detected from the class
            // body so the UI can state whether the file answers requests itself.
            let formatValue = Self.extractBotScalar(in: body, propertyPattern: #"static\s+format\s*=\s*"#)
            let capabilitiesValue = Self.extractBotValue(in: body, propertyPattern: #"static\s+capabilities\s*=\s*\{"#)
            let methods = Self.extractHookNames(from: body)
            return BotMetadata(
                className: className,
                baseClass: base,
                providerId: providerId,
                displayName: displayName,
                version: version,
                apiVersion: api,
                fieldsSummary: fields.isEmpty ? nil : fields.map(\.key).joined(separator: ", "),
                modelsSummary: models.isEmpty ? nil : models.map(\.id).joined(separator: ", "),
                rulesCount: rulesCount,
                fields: fields,
                models: models,
                rules: rules,
                methods: methods,
                format: formatValue,
                capabilities: capabilitiesValue,
                hasSend: Self.containsMethod(named: "send", in: body),
                hasModelsMethod: Self.containsMethod(named: "models", in: body),
                hasAuth: Self.containsMethod(named: "auth", in: body)
            )
        }
        return nil
    }

    /// True when `body` declares `name(...)` as a method (async/generator
    /// modifiers allowed). Used for `send`/`models`/`auth` presence checks.
    private static func containsMethod(named name: String, in body: String) -> Bool {
        let pattern = #"(?m)^\s*(?:static\s+)?(?:async\s+)?(?:\*\s*)?"# + NSRegularExpression.escapedPattern(for: name)
            + #"\s*\([^)]*\)\s*\{"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: body, options: [], range: NSRange(location: 0, length: (body as NSString).length)) != nil
    }

    /// Reads a single literal scalar (`'openai-chat'`, `1`, `true`) declared
    /// with `static <name> =`. Returns nil for computed expressions.
    private static func extractBotScalar(in body: String, propertyPattern: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: propertyPattern + #"\s*('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|-?[0-9]+(?:\.[0-9]+)?|true|false)"#) else { return nil }
        let ns = body as NSString
        guard let match = regex.firstMatch(in: body, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
        let raw = ns.substring(with: match.range(at: 1))
        if raw.hasPrefix("'") || raw.hasPrefix("\"") { return Self.jsUnescape(raw) }
        return raw
    }

    /// [R19.7 BOT-OFFICIAL] Method names that count as instance hooks. Includes
    /// the R19.5 flat hooks, the R19.6 Bot hooks and the official transform/
    /// send/models/auth methods, so the inspector does not hide capabilities.
    private static let knownBotMethods: Set<String> = [
        "headers", "onRequest", "onResponse", "onStreamEvent",
        "url", "params", "messages", "tools", "system", "auth", "send", "models"
    ]

    private static func extractHookNames(from body: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?m)^\s*(?:static\s+)?(?:async\s+)?(\*\s*)?([A-Za-z_$][A-Za-z0-9_$]*)\s*\([^)]*\)\s*\{"#) else { return [] }
        let ns = body as NSString
        var found = Set<String>()
        var ordered: [String] = []
        for match in regex.matches(in: body, options: [], range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 2))
            if knownBotMethods.contains(name), found.insert(name).inserted { ordered.append(name) }
        }
        return ordered
    }

    // MARK: - Bot Declarative Literal Parser (fields / models / rules)

    private struct JSLiteralReader {
        let chars: [Character]
        var i = 0
        init(_ text: String) { chars = Array(text) }

        mutating func skipTrivia() {
            while i < chars.count {
                let c = chars[i]
                if c.isWhitespace { i += 1; continue }
                if c == "/", i + 1 < chars.count {
                    if chars[i + 1] == "/" {
                        i += 2
                        while i < chars.count && chars[i] != "\n" { i += 1 }
                        continue
                    }
                    if chars[i + 1] == "*" {
                        i += 2
                        while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                        i = min(chars.count, i + 2)
                        continue
                    }
                }
                break
            }
        }

        private static func isIdentStart(_ c: Character) -> Bool {
            c == "_" || c == "$" || c.isLetter
        }
        private static func isIdentPart(_ c: Character) -> Bool {
            isIdentStart(c) || c.isNumber
        }

        mutating func parseIdentifier() -> String? {
            skipTrivia()
            guard i < chars.count, Self.isIdentStart(chars[i]) else { return nil }
            let start = i
            i += 1
            while i < chars.count && Self.isIdentPart(chars[i]) { i += 1 }
            return String(chars[start..<i])
        }

        mutating func parseString() -> String? {
            skipTrivia()
            guard i < chars.count, chars[i] == "\"" || chars[i] == "'" || chars[i] == "`" else { return nil }
            let quote = chars[i]
            i += 1
            var out = ""
            while i < chars.count {
                let c = chars[i]
                i += 1
                if c == quote { return out }
                if c == "\\" {
                    guard i < chars.count else { return nil }
                    let e = chars[i]
                    i += 1
                    switch e {
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "0": out.append("\0")
                    case "\\": out.append("\\")
                    case "'": out.append("'")
                    case "\"": out.append("\"")
                    case "`": out.append("`")
                    case "u":
                        var hex = ""
                        for _ in 0..<4 where i < chars.count { hex.append(chars[i]); i += 1 }
                        if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                            out.unicodeScalars.append(scalar)
                        } else { return nil }
                    case "x":
                        var hex = ""
                        for _ in 0..<2 where i < chars.count { hex.append(chars[i]); i += 1 }
                        if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                            out.unicodeScalars.append(scalar)
                        } else { return nil }
                    case "\n": break
                    default: out.append(e)
                    }
                    continue
                }
                if quote == "`" && c == "$" && i < chars.count && chars[i] == "{" { return nil }
                out.append(c)
            }
            return nil
        }

        mutating func parseNumber() -> Double? {
            skipTrivia()
            let start = i
            if i < chars.count, chars[i] == "-" || chars[i] == "+" { i += 1 }
            while i < chars.count {
                let c = chars[i]
                if c.isNumber || c == "." || c == "e" || c == "E" || c == "x" || c == "X" || c == "_"
                    || ((c == "+" || c == "-") && (chars[i - 1] == "e" || chars[i - 1] == "E")) {
                    i += 1
                } else { break }
            }
            let raw = String(chars[start..<i]).replacingOccurrences(of: "_", with: "")
            if raw.lowercased().hasPrefix("0x") { return Double(Int(raw.dropFirst(2), radix: 16) ?? 0) }
            return Double(raw)
        }

        mutating func parseValue(depth: Int = 0) -> BotValue? {
            guard depth < 32 else { return nil }
            skipTrivia()
            guard i < chars.count else { return nil }
            let c = chars[i]
            if c == "{" { return parseObject(depth: depth + 1) }
            if c == "[" { return parseArray(depth: depth + 1) }
            if c == "\"" || c == "'" || c == "`" { return parseString().map(BotValue.string) }
            if c == "-" || c == "+" || c.isNumber { return parseNumber().map(BotValue.number) }
            if c == "!" {
                i += 1
                guard let inner = parseValue(depth: depth + 1) else { return nil }
                return .bool(!(inner.boolValue ?? true))
            }
            if let ident = parseIdentifier() {
                switch ident {
                case "true": return .bool(true)
                case "false": return .bool(false)
                case "null", "undefined": return .null
                default: return nil
                }
            }
            return nil
        }

        mutating func parseArray(depth: Int) -> BotValue? {
            guard i < chars.count, chars[i] == "[" else { return nil }
            i += 1
            var items: [BotValue] = []
            while true {
                skipTrivia()
                guard i < chars.count else { return nil }
                if chars[i] == "]" { i += 1; return .array(items) }
                guard let value = parseValue(depth: depth) else { return nil }
                items.append(value)
                skipTrivia()
                guard i < chars.count else { return nil }
                if chars[i] == "," { i += 1; continue }
                if chars[i] == "]" { i += 1; return .array(items) }
                return nil
            }
        }

        mutating func parseObject(depth: Int) -> BotValue? {
            guard i < chars.count, chars[i] == "{" else { return nil }
            i += 1
            var object: [String: BotValue] = [:]
            while true {
                skipTrivia()
                guard i < chars.count else { return nil }
                if chars[i] == "}" { i += 1; return .object(object) }
                let key: String
                if chars[i] == "\"" || chars[i] == "'" || chars[i] == "`" {
                    guard let parsedKey = parseString() else { return nil }
                    key = parsedKey
                } else if let ident = parseIdentifier() {
                    key = ident
                } else {
                    return nil
                }
                skipTrivia()
                guard i < chars.count, chars[i] == ":" else { return nil }
                i += 1
                guard let value = parseValue(depth: depth) else { return nil }
                object[key] = value
                skipTrivia()
                guard i < chars.count else { return nil }
                if chars[i] == "," { i += 1; continue }
                if chars[i] == "}" { i += 1; return .object(object) }
                return nil
            }
        }
    }

    private static func parseJSValue(_ text: String) -> BotValue? {
        var reader = JSLiteralReader(text)
        guard let value = reader.parseValue() else { return nil }
        reader.skipTrivia()
        return reader.i >= reader.chars.count ? value : nil
    }

    private static func extractBotValue(in body: String, propertyPattern: String) -> BotValue? {
        guard let regex = try? NSRegularExpression(pattern: propertyPattern) else { return nil }
            let ns = body as NSString
            guard let match = regex.firstMatch(in: body, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
            let open = match.range.location + match.range.length - 1
            // `fields/models/rules` are arrays (`[`…`]`); official
            // `static capabilities` is an object (`{`…`}`). This helper used
            // to hard-code square brackets, so capabilities were always nil.
            let openChar = ns.character(at: open)
            let closeChar: unichar = openChar == 0x7B ? 0x7D : 0x5D
            guard openChar == 0x5B || openChar == 0x7B,
                  let close = Self.matchingDelimiter(in: ns, open: open, openChar: openChar, closeChar: closeChar) else { return nil }
        let literal = ns.substring(with: NSRange(location: open, length: close - open + 1))
        return Self.parseJSValue(literal)
    }

    private static func parseBotFields(_ value: BotValue?) -> [BotField] {
        guard let items = value?.arrayValue else { return [] }
        var seen = Set<String>()
        var fields: [BotField] = []
        for item in items {
            guard let o = item.objectValue,
                  let key = o["key"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty, seen.insert(key).inserted else { continue }
            let rawType = (o["type"]?.stringValue ?? "text").lowercased()
            let type: String
            switch rawType {
            case "secret", "password", "apikey": type = "secret"
            case "select", "enum", "picker", "choice", "dropdown": type = "select"
            case "textarea", "multiline", "text_area": type = "textarea"
            case "url", "uri", "endpoint": type = "url"
            case "number", "int", "integer", "float", "double": type = "number"
            case "boolean", "bool", "toggle", "switch", "checkbox": type = "boolean"
            default: type = "text"
            }
            var options: [BotFieldOption] = []
            if let rawOptions = o["options"]?.arrayValue {
                for opt in rawOptions {
                    if let s = opt.stringValue {
                        options.append(BotFieldOption(value: s, label: nil))
                    } else if let oo = opt.objectValue,
                              let v = (oo["value"] ?? oo["id"] ?? oo["key"])?.stringValue {
                        options.append(BotFieldOption(value: v, label: (oo["label"] ?? oo["name"] ?? oo["title"])?.stringValue))
                    }
                }
            }
            let label = (o["label"] ?? o["title"] ?? o["name"])?.stringValue
            let placeholder = (o["placeholder"] ?? o["hint"])?.stringValue
            let help = (o["help"] ?? o["description"] ?? o["desc"] ?? o["tooltip"])?.stringValue
            let defaultValue = (o["default"] ?? o["defaultValue"])?.stringValue
            fields.append(BotField(
                key: key, type: type, label: label, defaultValue: defaultValue, options: options,
                placeholder: placeholder, help: help, required: o["required"]?.boolValue ?? false))
        }
        return fields
    }

    private static func parseBotModels(_ value: BotValue?) -> [BotModel] {
        guard let items = value?.arrayValue else { return [] }
        var seen = Set<String>()
        var models: [BotModel] = []
        for item in items {
            var o: [String: BotValue] = [:]
            var rawId: String?
            if let s = item.stringValue {
                rawId = s
            } else if let obj = item.objectValue {
                o = obj
                rawId = (obj["id"] ?? obj["model"] ?? obj["modelId"] ?? obj["value"])?.stringValue
            }
            guard let id = rawId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty, seen.insert(id).inserted else { continue }
            var model = BotModel(id: id)
            model.name = (o["name"] ?? o["displayName"] ?? o["label"])?.stringValue
            model.contextWindow = (o["contextWindow"] ?? o["context_window"] ?? o["contextLength"] ?? o["maxContext"] ?? o["context"])?.intValue
            model.maxOutputTokens = (o["maxOutputTokens"] ?? o["max_output_tokens"] ?? o["outputTokens"])?.intValue
            model.supportsReasoning = (o["supportsReasoning"] ?? o["reasoning"] ?? o["supportsReasoningEffort"])?.boolValue
            if let vision = (o["supportsVision"] ?? o["vision"] ?? o["imageInput"] ?? o["supportsImageInput"])?.boolValue {
                model.supportsVision = vision
            } else if let modality = (o["modalities"] ?? o["modality"]) {
                let joined: String
                if let s = modality.stringValue { joined = s }
                else if let arr = modality.arrayValue { joined = arr.compactMap { $0.stringValue }.joined(separator: ",") }
                else { joined = "" }
                if !joined.isEmpty {
                    let lower = joined.lowercased()
                    model.supportsVision = lower.contains("vision") || lower.contains("image")
                }
            }
            model.provider = (o["provider"] ?? o["vendor"])?.stringValue
            // [R19.7 BOT-OFFICIAL] Per-model `capabilities` is a nested literal
            // object; preserve it for the deny-only capability resolver.
            model.capabilities = o["capabilities"]
            models.append(model)
        }
        return models
    }

    private static func parseBotRules(_ value: BotValue?) -> [BotRule] {
        guard let items = value?.arrayValue else { return [] }
        var rules: [BotRule] = []
        for item in items {
            guard let o = item.objectValue else { continue }
            var rule = BotRule()
            rule.when = o["when"]
            rule.defaults = (o["default"] ?? o["defaults"])?.objectValue
            rule.set = (o["set"] ?? o["body"] ?? o["apply"])?.objectValue
            if let rename = o["rename"]?.objectValue {
                var paths: [String: String] = [:]
                for (from, to) in rename {
                    if let target = to.stringValue, !target.isEmpty { paths[from] = target }
                }
                if !paths.isEmpty { rule.rename = paths }
            }
            if let remove = o["remove"]?.arrayValue {
                let paths = remove.compactMap { $0.stringValue }
                if !paths.isEmpty { rule.remove = paths }
            }
            rule.headers = (o["headers"] ?? o["header"])?.objectValue
            rule.stop = o["stop"]?.boolValue
            let hasAction = rule.defaults != nil || rule.set != nil || rule.rename != nil
                || rule.remove != nil || rule.headers != nil
            if hasAction { rules.append(rule) }
        }
        return rules
    }

    private static func extractStaticProperties(from body: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"static\s+(id|name|version|api)\s*=\s*('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|-?[0-9]+(?:\.[0-9]+)?)"#) else { return [:] }
        let ns = body as NSString
        var result: [String: String] = [:]
        for match in regex.matches(in: body, options: [], range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1))
            let raw = ns.substring(with: match.range(at: 2))
            if raw.hasPrefix("'") || raw.hasPrefix("\"") {
                result[key] = Self.jsUnescape(raw)
            } else {
                result[key] = raw
            }
        }
        return result
    }

    private static func extractRulesCount(from body: String) -> Int? {
        guard let propertyRegex = try? NSRegularExpression(pattern: #"(?:static\s+)?rules\s*=\s*\["#) else { return nil }
        let ns = body as NSString
        guard let match = propertyRegex.firstMatch(in: body, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
        let open = match.range.location + match.range.length - 1
        guard let close = Self.matchingDelimiter(in: ns, open: open, openChar: 0x5B, closeChar: 0x5D) else { return nil }
        let content = ns.substring(with: NSRange(location: open + 1, length: close - open - 1))
        guard let whenRegex = try? NSRegularExpression(pattern: #"\bwhen\s*:"#) else { return nil }
        let count = whenRegex.numberOfMatches(in: content, options: [], range: NSRange(location: 0, length: (content as NSString).length))
        return count
    }

    private static func matchingDelimiter(in ns: NSString, open: Int, openChar: unichar, closeChar: unichar) -> Int? {
        let length = ns.length
        guard open >= 0, open < length, ns.character(at: open) == openChar else { return nil }
        var depth = 0
        var i = open
        while i < length {
            let c = ns.character(at: i)
            if c == 0x22 || c == 0x27 || c == 0x60 {
                let quote = c
                i += 1
                while i < length {
                    let r = ns.character(at: i)
                    i += 1
                    if r == 0x5C && i < length { i += 1; continue }
                    if r == quote { break }
                }
                continue
            }
            if c == 0x2F && i + 1 < length {
                let n = ns.character(at: i + 1)
                if n == 0x2F {
                    i += 2
                    while i < length && ns.character(at: i) != 0x0A { i += 1 }
                    continue
                }
                if n == 0x2A {
                    i += 2
                    while i + 1 < length && !(ns.character(at: i) == 0x2A && ns.character(at: i + 1) == 0x2F) { i += 1 }
                    i = min(length, i + 2)
                    continue
                }
            }
            if c == openChar { depth += 1 }
            else if c == closeChar {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func jsUnescape(_ literal: String) -> String {
        guard literal.count >= 2 else { return literal }
        let inner = String(literal.dropFirst().dropLast())
        var out = ""
        var iterator = inner.makeIterator()
        var pending: Character?
        while let ch = pending ?? iterator.next() {
            pending = nil
            guard ch == "\\" else { out.append(ch); continue }
            guard let next = iterator.next() else { break }
            switch next {
            case "n": out.append("\n")
            case "r": out.append("\r")
            case "t": out.append("\t")
            case "b": out.append("\u{08}")
            case "f": out.append("\u{0C}")
            case "\\": out.append("\\")
            case "'": out.append("'")
            case "\"": out.append("\"")
            case "u":
                var hex = ""
                for _ in 0..<4 {
                    guard let h = iterator.next() else { break }
                    hex.append(h)
                }
                if let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                    out.unicodeScalars.append(scalar)
                } else {
                    out += "\\u" + hex
                }
            default:
                out.append(next)
            }
        }
        return out
    }

    func remove(_ id: String) {
        lock.lock()
        loadLocked()
        guard let d = state.definitions.first(where: { $0.id == id }) else { lock.unlock(); return }
        for providerId in d.providerIds { invalidateModelsLocked(providerId) }
        state.definitions.removeAll { $0.id == id }
        scheduleSaveLocked()
        lock.unlock()
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(d.fileName))
    }

    // MARK: - State Snapshot Helpers

    fileprivate struct ActiveFlags {
        let definitions: [Definition]
        let logsEnabled: Bool
        let traceEnabled: Bool
    }

    private func activeState(providerId: String) -> ActiveFlags {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        return ActiveFlags(
            definitions: state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) },
            logsEnabled: state.logProviders.contains(providerId),
            traceEnabled: state.traceProviders.contains(providerId)
        )
    }

    /// Returns nil only when a definition was concurrently removed. Active
    /// definitions with missing/invalid script files still throw code 2.
    private func loadSource(for definition: Definition, providerId: String) throws -> String? {
        guard !definition.fileName.isEmpty,
              URL(fileURLWithPath: definition.fileName).lastPathComponent == definition.fileName,
              definition.fileName != ".", definition.fileName != ".." else {
            throw NSError(domain: "ProviderDefinition", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: pdLocalized("Installed definition is missing")])
        }
        guard let source = try? String(contentsOf: directory.appendingPathComponent(definition.fileName), encoding: .utf8) else {
            lock.lock(); loadLocked()
            let stillActive = state.definitions.contains { $0.id == definition.id && $0.enabled && $0.providerIds.contains(providerId) }
            lock.unlock()
            if stillActive { throw NSError(domain: "ProviderDefinition", code: 2, userInfo: [NSLocalizedDescriptionKey: pdLocalized("Installed definition is missing")]) }
            return nil
        }
        return source
    }

    private func hookBindings(providerId: String, marker: String) throws -> [(Definition, String)] {
        let active = activeState(providerId: providerId).definitions
        var result: [(Definition, String)] = []
        for definition in active {
            guard let source = try loadSource(for: definition, providerId: providerId) else { continue }
            if source.contains(marker) { result.append((definition, source)) }
        }
        return result
    }

    fileprivate func logFlags(providerId: String) -> (logs: Bool, trace: Bool) {
        let active = activeState(providerId: providerId)
        return (active.logsEnabled, active.traceEnabled)
    }

    fileprivate func appendLog(kind: String, providerId: String, message: String) {
        lock.lock(); defer { lock.unlock() }
        loadLocked()
        state.logs.append(Entry(providerId: providerId, kind: kind, message: message))
        if state.logs.count > logLimit { state.logs.removeFirst(state.logs.count - logLimit) }
        scheduleSaveLocked()
    }

    fileprivate func recordError(_ error: Error, providerId: String, stage: String,
                                 redactor: LogRedactor, logsEnabled: Bool, traceEnabled: Bool) {
        guard logsEnabled || traceEnabled else { return }
        appendLog(kind: "error", providerId: providerId,
                  message: redactor.redact("\(stage): \(error.localizedDescription)"))
    }

    private static func timeoutError(_ stage: String) -> NSError {
        NSError(domain: "ProviderDefinition", code: 7,
                userInfo: [NSLocalizedDescriptionKey: pdLocalizedFormat("Definition execution timed out (%@)", stage)])
    }

    // MARK: - Request Hook

    /// Runs every enabled definition associated with `providerId` in install
    /// order. Each stage's output request feeds the next stage. Any thrown JS
    /// error/timeout aborts the whole request; concurrent removal skips that
    /// definition and continues with the request unchanged.
    func prepare(_ request: URLRequest, providerId: String?) throws -> URLRequest {
        guard let providerId, isEnabled else { return request }
        let active = activeState(providerId: providerId)
        guard !active.definitions.isEmpty else { return request }
        let overallDeadline = Date().addingTimeInterval(chainTimeoutSeconds)
        var current = request
        var redactor = LogRedactor()
        redactor.absorb(headers: request.allHTTPHeaderFields ?? [:], url: request.url)
        for definition in active.definitions {
            let deadline = min(overallDeadline, Date().addingTimeInterval(hookTimeoutSeconds))
            guard deadline.timeIntervalSinceNow > 0.05 else {
                let error = Self.timeoutError("onRequest \(definition.name)")
                recordError(error, providerId: providerId, stage: "onRequest", redactor: redactor,
                            logsEnabled: active.logsEnabled, traceEnabled: active.traceEnabled)
                throw error
            }
            do {
                guard let source = try loadSource(for: definition, providerId: providerId) else { continue }
                let executor = DefinitionJSExecutor(definition: definition, source: source,
                                                    fetchHandler: fetchHandler,
                                                    startupTimeout: max(0.05, deadline.timeIntervalSinceNow))
                defer { executor.close() }
                try executor.start(timeout: max(0.05, deadline.timeIntervalSinceNow))
                let call = try executor.performRequest(request: current, providerId: providerId, deadline: deadline)
                redactor.absorb(headers: call.value.request.allHTTPHeaderFields ?? [:], url: call.value.request.url)
                if call.value.invoked, active.logsEnabled || active.traceEnabled {
                    let raw = "\(definition.name): \(current.httpMethod ?? "GET") \(current.url?.host ?? "unknown") onRequest; "
                        + call.consoleMessages.joined(separator: " | ")
                    appendLog(kind: active.traceEnabled ? "trace" : "log", providerId: providerId,
                              message: redactor.redact(raw))
                }
                current = call.value.request
            } catch {
                recordError(error, providerId: providerId, stage: "onRequest(\(definition.name))",
                            redactor: redactor, logsEnabled: active.logsEnabled, traceEnabled: active.traceEnabled)
                throw error
            }
        }
        return current
    }

    // MARK: - Response Hook

    func hasResponseHook(providerId: String?) -> Bool {
        guard let providerId, isEnabled else { return false }
        return ((try? hookBindings(providerId: providerId, marker: "onResponse"))?.isEmpty == false)
    }

    /// Applies `onResponse` for non-streaming responses in install order.
    /// Status/headers/body each may be replaced by any stage; later stages see
    /// earlier rewrites. Any JS error/timeout aborts and propagates.
    func transformResponse(providerId: String?, request: URLRequest?, url: URL?,
                           statusCode: Int, headers: [String: String], body: Data) throws -> ResponseMutation {
        let original = ResponseMutation(statusCode: statusCode, headers: headers, body: body, url: url ?? request?.url)
        guard let providerId, isEnabled else { return original }
        let bindings = try hookBindings(providerId: providerId, marker: "onResponse")
        guard !bindings.isEmpty else { return original }
        let flags = activeState(providerId: providerId)
        let overallDeadline = Date().addingTimeInterval(chainTimeoutSeconds)
        var current = HookResponse(statusCode: statusCode, headers: headers,
                                   bodyString: String(decoding: body, as: UTF8.self),
                                   urlString: (url ?? request?.url)?.absoluteString ?? "")
        var redactor = LogRedactor()
        redactor.absorb(headers: request?.allHTTPHeaderFields ?? [:], url: request?.url)
        redactor.absorb(headers: headers, url: url ?? request?.url)
        for (definition, source) in bindings {
            let deadline = min(overallDeadline, Date().addingTimeInterval(hookTimeoutSeconds))
            guard deadline.timeIntervalSinceNow > 0.05 else {
                let error = Self.timeoutError("onResponse \(definition.name)")
                recordError(error, providerId: providerId, stage: "onResponse", redactor: redactor,
                            logsEnabled: flags.logsEnabled, traceEnabled: flags.traceEnabled)
                throw error
            }
            do {
                let executor = DefinitionJSExecutor(definition: definition, source: source,
                                                    fetchHandler: fetchHandler,
                                                    startupTimeout: max(0.05, deadline.timeIntervalSinceNow))
                defer { executor.close() }
                try executor.start(timeout: max(0.05, deadline.timeIntervalSinceNow))
                let call = try executor.performResponse(current, providerId: providerId, deadline: deadline)
                if call.value.invoked {
                    current = call.value.response
                    redactor.absorb(headers: current.headers, url: URL(string: current.urlString))
                    if flags.logsEnabled || flags.traceEnabled {
                        let raw = "\(definition.name): status \(call.value.originalStatus) onResponse; "
                            + call.consoleMessages.joined(separator: " | ")
                        appendLog(kind: flags.traceEnabled ? "trace" : "log", providerId: providerId,
                                  message: redactor.redact(raw))
                    }
                }
            } catch {
                recordError(error, providerId: providerId, stage: "onResponse(\(definition.name))",
                            redactor: redactor, logsEnabled: flags.logsEnabled, traceEnabled: flags.traceEnabled)
                throw error
            }
        }
        return ResponseMutation(statusCode: current.statusCode, headers: current.headers,
                                body: Data(current.bodyString.utf8), url: URL(string: current.urlString))
    }

    /// Convenience for URLSession-backed providers: rewrites status/headers/body
    /// and rebuilds the HTTPURLResponse before error mapping/JSON parsing.
    func transformResponse(providerId: String?, request: URLRequest, response: URLResponse, data: Data) throws -> (URLResponse, Data) {
        guard let http = response as? HTTPURLResponse else {
            return (response, data)
        }
        let mutation = try transformResponse(providerId: providerId, request: request, url: http.url,
                                             statusCode: http.statusCode,
                                             headers: Self.httpHeaders(from: http), body: data)
        let rebuilt = HTTPURLResponse(url: http.url ?? request.url ?? URL(string: "about:blank")!,
                                      statusCode: mutation.statusCode, httpVersion: nil,
                                      headerFields: mutation.headers) ?? http
        return (rebuilt, mutation.body)
    }

    static func httpHeaders(from response: URLResponse) -> [String: String] {
        guard let http = response as? HTTPURLResponse else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in http.allHeaderFields { out["\(key)"] = "\(value)" }
        return out
    }

    // MARK: - Streaming Hook Session

    /// Live SSE line transformer. Created only when at least one active linked
    /// definition contains `onStreamEvent`; otherwise `makeStreamSession`
    /// returns nil and all bytes pass through untouched. Each definition keeps
    /// one worker/JSContext for the stream so script parse cost is paid once.
    func makeStreamSession(providerId: String?, request: URLRequest?,
                           statusCode: Int, headers: [String: String]) throws -> StreamSession? {
        guard let providerId, isEnabled else { return nil }
        let bindings = try hookBindings(providerId: providerId, marker: "onStreamEvent")
        guard !bindings.isEmpty else { return nil }
        return try StreamSession(runtime: self, providerId: providerId, request: request,
                                 statusCode: statusCode, headers: headers, rawBindings: bindings)
    }

    final class StreamSession {
        private let runtime: ProviderDefinitionRuntime
        private let providerId: String
        private let urlString: String
        private let statusCode: Int
        private let logsEnabled: Bool
        private let traceEnabled: Bool
        private var bindings: [StreamBinding]
        private var redactor: LogRedactor
        private let lock = NSLock()
        private var closed = false
        private var buffer = Data()
        private let maxLineBufferBytes = 1_048_576

        private final class StreamBinding {
            let definition: Definition
            let executor: DefinitionJSExecutor
            init(definition: Definition, executor: DefinitionJSExecutor) {
                self.definition = definition
                self.executor = executor
            }
        }

        fileprivate init(runtime: ProviderDefinitionRuntime, providerId: String,
                         request: URLRequest?, statusCode: Int, headers: [String: String],
                         rawBindings: [(Definition, String)]) throws {
            self.runtime = runtime
            self.providerId = providerId
            self.urlString = request?.url?.absoluteString ?? ""
            self.statusCode = statusCode
            let flags = runtime.logFlags(providerId: providerId)
            self.logsEnabled = flags.logs
            self.traceEnabled = flags.trace
            var redactor = LogRedactor()
            redactor.absorb(headers: request?.allHTTPHeaderFields ?? [:], url: request?.url)
            redactor.absorb(headers: headers, url: request?.url)
            self.redactor = redactor
            var created: [StreamBinding] = []
            do {
                for (definition, source) in rawBindings {
                    let executor = DefinitionJSExecutor(definition: definition, source: source,
                                                        fetchHandler: runtime.fetchHandler,
                                                        startupTimeout: runtime.hookTimeoutSeconds)
                    do {
                        try executor.start(timeout: runtime.hookTimeoutSeconds)
                    } catch {
                        executor.close()
                        throw error
                    }
                    created.append(StreamBinding(definition: definition, executor: executor))
                }
            } catch {
                for binding in created { binding.executor.close() }
                throw error
            }
            self.bindings = created
        }

        deinit { cancel() }

        /// Transform one SSE line through the chain. Blank lines and lines
        /// without a rewrite pass through; a changed line may be logged once.
        func transform(line: String) throws -> String {
            lock.lock()
            if closed { lock.unlock(); return line }
            do {
                let result = try transformUnlocked(line)
                lock.unlock()
                return result
            } catch {
                lock.unlock()
                throw error
            }
        }

        /// Data-level bridge for URLProtocol streams. Buffers partial lines and
        /// returns transformed complete lines; incomplete bytes stay buffered.
        func transformData(_ data: Data) throws -> Data {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return data }
            buffer.append(data)
            var output = Data()
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex...newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                output.append(try transformBufferedLine(lineData))
            }
            if buffer.count > maxLineBufferBytes {
                let raw = buffer
                buffer.removeAll(keepingCapacity: false)
                output.append(raw)
            }
            return output
        }

        /// Flush any trailing unterminated line, stop workers and return the
        /// remaining bytes to deliver before didFinishLoading.
        func finish() throws -> Data {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return Data() }
            closed = true
            let tail = buffer
            buffer.removeAll()
            defer { for binding in bindings { binding.executor.close() } }
            guard !tail.isEmpty else { return Data() }
            let raw = String(decoding: tail, as: UTF8.self)
            let transformed = try transformUnlocked(raw)
            return Data(transformed.utf8)
        }

        func cancel() {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            closed = true
            buffer.removeAll(keepingCapacity: false)
            let executors = bindings.map { $0.executor }
            lock.unlock()
            for executor in executors { executor.close() }
        }

        private func transformBufferedLine(_ lineData: Data) throws -> Data {
            var line = lineData
            var hadCR = false
            if line.last == 0x0D { line.removeLast(); hadCR = true }
            let raw = String(decoding: line, as: UTF8.self)
            let transformed = raw.isEmpty ? raw : try transformUnlocked(raw)
            var out = Data(transformed.utf8)
            if hadCR { out.append(0x0D) }
            out.append(0x0A)
            return out
        }

        private func transformUnlocked(_ line: String) throws -> String {
            var current = line
            for binding in bindings {
                let deadline = Date().addingTimeInterval(runtime.hookTimeoutSeconds)
                do {
                    let call = try binding.executor.performStream(
                        line: current, providerId: providerId, urlString: urlString,
                        statusCode: statusCode, deadline: deadline)
                    if call.value.invoked, let next = call.value.line, next != current {
                        current = next
                        if logsEnabled || traceEnabled {
                            let preview = String(current.prefix(500))
                            let suffix = call.consoleMessages.isEmpty ? "" : " | " + call.consoleMessages.joined(separator: " | ")
                            runtime.appendLog(kind: traceEnabled ? "trace" : "log", providerId: providerId,
                                              message: redactor.redact("\(binding.definition.name): onStreamEvent -> \(preview)\(suffix)"))
                        }
                    }
                } catch {
                    runtime.recordError(error, providerId: providerId,
                                        stage: "onStreamEvent(\(binding.definition.name))",
                                        redactor: redactor, logsEnabled: logsEnabled, traceEnabled: traceEnabled)
                    throw error
                }
            }
            return current
        }
    }

    // MARK: - Log Redaction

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
    fileprivate struct LogRedactor {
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

    // MARK: - Worker JS Executor

    fileprivate struct HookResponse {
        var statusCode: Int
        var headers: [String: String]
        var bodyString: String
        var urlString: String
    }
    private struct RequestHookResult {
        let request: URLRequest
        let invoked: Bool
    }
    private struct ResponseHookResult {
        let response: HookResponse
        let originalStatus: Int
        let invoked: Bool
    }
    private struct StreamHookResult {
        let line: String?
        let invoked: Bool
    }
    /// [R19.7 BOT-OFFICIAL] `models(ctx)` outcome; nil models = no method.
    private struct ModelsHookResult {
        let models: [BotModel]?
    }
    /// [R19.7 BOT-OFFICIAL] `send(req, ctx)` outcome; nil = no send method.
    private struct SendHookResult {
        let format: String
        let chunks: [BotValue]
    }
    private struct HookCall<T> {
        let value: T
        let consoleMessages: [String]
    }

    private final class HookResultBox<T> {
        private let lock = NSLock()
        private var value: Result<T, Error>?
        func set(_ result: Result<T, Error>) {
            lock.lock(); value = result; lock.unlock()
        }
        func take() -> Result<T, Error>? {
            lock.lock(); defer { lock.unlock() }; return value
        }
    }

    /// Dedicated thread + JSContext for one definition's hook calls. The worker
    /// owns the context exclusively (JavaScriptCore thread affinity). Caller
    /// waits with a deadline; the instrumented JS tick stops loops by deadline,
    /// and the semaphore is a backstop that returns code 7 even if it cannot.
    private final class DefinitionJSExecutor: @unchecked Sendable {
        private let condition = NSCondition()
        private var jobs: [() -> Void] = []
        private var stopping = false
        private var ready = false
        private var finished = false
        private var startupError: Error?
        private var context: JSContext?
        private var hooks: JSValue?
        private let definition: Definition
        private let source: String
        private let fetchHandler: ProviderDefinitionRuntime.FetchHandler?
        private let botConfig: [String: Any]
        private let botFields: [BotField]
        private let botRules: [BotRule]
        private let botModelsForContext: [BotModel]
        private let botFormat: String?
        private var botProviderInstance: JSValue?
        private var botInstanceError: String?
        private var botInstanceTimedOut = false
        private var callDeadline: Date
        private var settled: (status: String, payload: String)?
        private var jsException: String?
        private var timedOut = false
        private var consoleMessages: [String] = []
        private var baseConsoleMessages: [String] = []
        private var consoleCharacters = 0
        private let maxConsoleMessages = 64
        private let maxConsoleCharacters = 8_000
        private let maxConsoleLine = 500
        private var workerThread: Thread?

        init(definition: Definition, source: String,
             fetchHandler: ProviderDefinitionRuntime.FetchHandler?, startupTimeout: TimeInterval) {
            self.definition = definition
            self.source = source
            self.fetchHandler = fetchHandler
            let extracted = ProviderDefinitionRuntime.extractBotMetadata(from: source)
            let fields = definition.botFields ?? extracted?.fields ?? []
            self.botFields = fields
            self.botRules = definition.botRules ?? extracted?.rules ?? []
            self.botModelsForContext = definition.botModels ?? extracted?.models ?? []
            self.botFormat = definition.botFormat ?? extracted?.format
            self.botConfig = ProviderDefinitionRuntime.botConfig(for: definition, fields: fields)
            self.callDeadline = Date().addingTimeInterval(max(0.05, startupTimeout))
            let thread = Thread { [weak self] in
                guard let self else { return }
                self.workerMain()
            }
            thread.name = "app.minis.provider-definition-js"
            self.workerThread = thread
            thread.start()
        }

        func start(timeout: TimeInterval) throws {
            let deadline = Date().addingTimeInterval(max(0.05, timeout))
            condition.lock()
            while !ready && !finished {
                if !condition.wait(until: deadline) { break }
            }
            let error = startupError
            let isReady = ready
            condition.unlock()
            if let error { throw error }
            if !isReady {
                close()
                throw ProviderDefinitionRuntime.timeoutError("JS startup")
            }
        }

        func close() {
            condition.lock()
            if !stopping { stopping = true; condition.signal() }
            condition.unlock()
        }

        private func appendConsole(_ line: String) {
            guard consoleMessages.count < maxConsoleMessages,
                  consoleCharacters < maxConsoleCharacters else { return }
            let allowed = min(maxConsoleLine, maxConsoleCharacters - consoleCharacters)
            let clipped = String(line.prefix(allowed))
            consoleCharacters += clipped.count
            consoleMessages.append(clipped)
        }

        private func workerMain() {
            let ctx = JSContext()!
            self.context = ctx
            ctx.exceptionHandler = { [weak self] _, error in
                self?.jsException = error?.toString()
            }
            let logBlock: @convention(block) (String) -> Void = { [weak self] line in
                self?.appendConsole(line)
            }
            ctx.setObject(logBlock, forKeyedSubscript: "__minisPdNativeLog" as NSString)
            let deadlineBlock: @convention(block) () -> Double = { [weak self] in
                guard let self else { return 0 }
                return self.callDeadline.timeIntervalSince1970 * 1000.0
            }
            ctx.setObject(deadlineBlock, forKeyedSubscript: "__minisPdDeadlineMs" as NSString)
            let settleBlock: @convention(block) (String, String) -> Void = { [weak self] status, payload in
                self?.settled = (status, payload)
            }
            ctx.setObject(settleBlock, forKeyedSubscript: "__minisPdSettle" as NSString)
            let timeoutBlock: @convention(block) () -> Void = { [weak self] in
                self?.timedOut = true
            }
            ctx.setObject(timeoutBlock, forKeyedSubscript: "__minisPdNoteTimeout" as NSString)
            let fetchBlock: @convention(block) (String, String) -> NSDictionary = { [weak self] urlString, optionsJSON in
                guard let self else { return NSDictionary(dictionary: ["error": "executor deallocated"]) }
                return self.nativeFetch(urlString: urlString, optionsJSON: optionsJSON)
            }
            ctx.setObject(fetchBlock, forKeyedSubscript: "__minisPdFetchNative" as NSString)
            // [R19.7 BOT-OFFICIAL] host.* bridges. Keys are scoped per provider
            // so two providers cannot read each other's stored state.
            let storeGetBlock: @convention(block) (String) -> String? = { [weak self] key in
                self?.nativeStoreGet(key: key)
            }
            ctx.setObject(storeGetBlock, forKeyedSubscript: "__minisPdStoreGet" as NSString)
            let storeSetBlock: @convention(block) (String, String) -> Void = { [weak self] key, value in
                self?.nativeStoreSet(key: key, value: value)
            }
            ctx.setObject(storeSetBlock, forKeyedSubscript: "__minisPdStoreSet" as NSString)
            let storeDeleteBlock: @convention(block) (String) -> Void = { [weak self] key in
                self?.nativeStoreDelete(key: key)
            }
            ctx.setObject(storeDeleteBlock, forKeyedSubscript: "__minisPdStoreDelete" as NSString)
            let sleepBlock: @convention(block) (Double) -> Void = { ms in
                // Only ever used inside host.sleep(); bounded by the same hook
                // deadline as any other work so a definition cannot stall a turn.
                Thread.sleep(forTimeInterval: max(0, min(2.0, ms / 1000.0)))
            }
            ctx.setObject(sleepBlock, forKeyedSubscript: "__minisPdSleepNative" as NSString)
            let uuidBlock: @convention(block) () -> String = { UUID().uuidString.lowercased() }
            ctx.setObject(uuidBlock, forKeyedSubscript: "__minisPdUuidNative" as NSString)
            let sha256Block: @convention(block) (String) -> String = { DefinitionJSExecutor.sha256Hex($0) }
            ctx.setObject(sha256Block, forKeyedSubscript: "__minisPdSha256Native" as NSString)
            let hmacBlock: @convention(block) (String, String) -> String = { data, key in
                DefinitionJSExecutor.hmacSHA256Hex(data: data, key: key)
            }
            ctx.setObject(hmacBlock, forKeyedSubscript: "__minisPdHmacSha256Native" as NSString)
            let base64EncodeBlock: @convention(block) (String) -> String = { Data($0.utf8).base64EncodedString() }
            ctx.setObject(base64EncodeBlock, forKeyedSubscript: "__minisPdBase64EncodeNative" as NSString)
            let base64DecodeBlock: @convention(block) (String) -> String = { encoded in
                guard let data = Data(base64Encoded: encoded) else { return "" }
                return String(decoding: data, as: UTF8.self)
            }
            ctx.setObject(base64DecodeBlock, forKeyedSubscript: "__minisPdBase64DecodeNative" as NSString)
            let supportsBlock: @convention(block) (String) -> Bool = { name in
                DefinitionJSExecutor.hostSupports(name)
            }
            ctx.setObject(supportsBlock, forKeyedSubscript: "__minisPdSupportsNative" as NSString)
            let localizeBlock: @convention(block) (String) -> String = { key in pdLocalized(key) }
            ctx.setObject(localizeBlock, forKeyedSubscript: "__minisPdLocalizeNative" as NSString)

            self.jsException = nil
            _ = ctx.evaluateScript(ProviderDefinitionRuntime.jsPreamble)
            let startupFailure = self.jsException
            if let startupFailure {
                self.startupError = Self.hookError(from: startupFailure, stage: "JS preamble", code: 3)
            } else {
                let instrumented = ProviderDefinitionRuntime.instrumentLoopConditions(source)
                let wrapped = "(function(__minisPdTick){\nvar __minisPdHooks = (function(){\n"
                    + instrumented
                    + "\nreturn { onRequest: (typeof onRequest === 'function' ? onRequest : null), onResponse: (typeof onResponse === 'function' ? onResponse : null), onStreamEvent: (typeof onStreamEvent === 'function' ? onStreamEvent : null) };\n})();\nreturn __minisPdHooks;\n})(__minisPdTick)"
                self.jsException = nil
                let value = ctx.evaluateScript(wrapped)
                if self.timedOut {
                    self.startupError = ProviderDefinitionRuntime.timeoutError("JS load")
                } else if let err = self.jsException ?? ctx.exception?.toString() {
                    self.startupError = Self.hookError(from: err, stage: "JS load", code: 3)
                } else if let value, value.isObject {
                    self.hooks = value
                    self.captureBotProvider(context: ctx)
                } else {
                    self.startupError = NSError(domain: "ProviderDefinition", code: 3,
                                               userInfo: [NSLocalizedDescriptionKey: pdLocalized("JS load did not produce hooks")])
                }
            }
            self.baseConsoleMessages = self.consoleMessages
            condition.lock()
            ready = true
            condition.broadcast()
            condition.unlock()

            while true {
                condition.lock()
                while jobs.isEmpty && !stopping { condition.wait() }
                if jobs.isEmpty && stopping { condition.unlock(); break }
                let job = jobs.removeFirst()
                condition.unlock()
                job()
            }
            condition.lock()
            finished = true
            ready = true
            condition.broadcast()
            condition.unlock()
            self.hooks = nil
            self.context = nil
        }

        /// Bot-style definitions call `registerProvider(Class)` at top level.
        /// Capture the first registered class and construct one instance with the
        /// effective config (`ctx.config`) so `headers`/`onRequest`/`onResponse`/
        /// `onStreamEvent` and the base-class shim's `this.config` all share it.
        /// Constructor failure is remembered and raised when a Bot hook is needed.
        private func captureBotProvider(context: JSContext) {
            guard let active = context.objectForKeyedSubscript("__minisPdActiveProviderClass"),
                  !active.isUndefined, !active.isNull else { return }
            self.jsException = nil
            self.timedOut = false
            let configLiteral = ProviderDefinitionRuntime.jsStringLiteral(Self.jsonString(botConfig))
            _ = context.evaluateScript("(function(){try{globalThis.__minisPdBotInstance=new __minisPdActiveProviderClass(JSON.parse(\(configLiteral)));globalThis.__minisPdBotInstanceError=null;}catch(e){globalThis.__minisPdBotInstance=null;globalThis.__minisPdBotInstanceError=String(e);}})();")
            if self.timedOut {
                self.botInstanceTimedOut = true
                self.botInstanceError = "__MINIS_PROVIDER_DEFINITION_TIMEOUT__"
                return
            }
            if let errorValue = context.objectForKeyedSubscript("__minisPdBotInstanceError"),
               !errorValue.isUndefined, !errorValue.isNull {
                self.botInstanceError = errorValue.toString()
            }
            if let instance = context.objectForKeyedSubscript("__minisPdBotInstance"),
               !instance.isUndefined, !instance.isNull {
                self.botProviderInstance = instance
            }
        }

        private func perform<T>(deadline: Date, _ work: @escaping (JSContext, JSValue) throws -> T) throws -> HookCall<T> {
            let box = HookResultBox<HookCall<T>>()
            let done = DispatchSemaphore(value: 0)
            let job: () -> Void = { [weak self] in
                guard let self, let context = self.context, let hooks = self.hooks else {
                    box.set(.failure(NSError(domain: "ProviderDefinition", code: 3,
                                             userInfo: [NSLocalizedDescriptionKey: pdLocalized("Definition worker is not available")])))
                    done.signal()
                    return
                }
                self.callDeadline = deadline
                self.consoleMessages = self.baseConsoleMessages
                self.consoleCharacters = self.consoleMessages.reduce(0) { $0 + $1.count }
                self.settled = nil
                self.jsException = nil
                self.timedOut = false
                do {
                    let value = try work(context, hooks)
                    let console = self.consoleMessages
                    box.set(.success(HookCall(value: value, consoleMessages: console)))
                } catch {
                    box.set(.failure(error))
                }
                done.signal()
            }
            condition.lock()
            if stopping || !ready {
                let error = startupError ?? NSError(domain: "ProviderDefinition", code: 3,
                                                    userInfo: [NSLocalizedDescriptionKey: pdLocalized("Definition worker is stopped")])
                condition.unlock()
                throw error
            }
            jobs.append(job)
            condition.signal()
            condition.unlock()
            let wait = max(0.01, deadline.timeIntervalSinceNow + 0.35)
            if done.wait(timeout: .now() + wait) == .timedOut {
                close()
                throw ProviderDefinitionRuntime.timeoutError("JS worker")
            }
            guard let result = box.take() else {
                throw NSError(domain: "ProviderDefinition", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: pdLocalized("Definition worker returned no result")])
            }
            return try result.get()
        }

        func performRequest(request: URLRequest, providerId: String, deadline: Date) throws -> HookCall<RequestHookResult> {
            try perform(deadline: deadline) { context, hooks in
                try self.runRequestHook(context: context, hooks: hooks, request: request, providerId: providerId)
            }
        }
        func performResponse(_ response: HookResponse, providerId: String, deadline: Date) throws -> HookCall<ResponseHookResult> {
            try perform(deadline: deadline) { context, hooks in
                try self.runResponseHook(context: context, hooks: hooks, response: response, providerId: providerId)
            }
        }
        func performStream(line: String, providerId: String, urlString: String,
                           statusCode: Int, deadline: Date) throws -> HookCall<StreamHookResult> {
            try perform(deadline: deadline) { context, hooks in
                try self.runStreamHook(context: context, hooks: hooks, line: line, providerId: providerId,
                                       urlString: urlString, statusCode: statusCode)
            }
        }

        /// [R19.7 BOT-OFFICIAL] `async models(ctx)`. Returns nil when the class
        /// has no models method (no dynamic list, static `models` still apply).
        func performModels(providerId: String, deadline: Date) throws -> [BotModel]? {
            let call = try perform(deadline: deadline) { context, _ -> ModelsHookResult in
                guard let helper = context.objectForKeyedSubscript("__minisPdCallModels"),
                      !helper.isUndefined, !helper.isNull else { return ModelsHookResult(models: nil) }
                let ctxInfo: [String: Any] = ["config": self.botConfig, "isAgentLoop": true,
                                              "signal": ["aborted": false]]
                self.jsException = nil
                self.timedOut = false
                self.settled = nil
                guard let promise = helper.call(withArguments: [Self.jsonString(ctxInfo)]),
                      !promise.isNull, !promise.isUndefined else {
                    if let err = self.jsException {
                        throw Self.hookError(from: err, stage: "models", code: 4)
                    }
                    return ModelsHookResult(models: nil)
                }
                let payload = try self.awaitPromise(promise, context: context, stage: "models", errorCode: 4)
                guard let data = payload.data(using: .utf8),
                      let raw = try? JSONSerialization.jsonObject(with: data) else {
                    return ModelsHookResult(models: nil)
                }
                if raw is NSNull { return ModelsHookResult(models: nil) }
                return ModelsHookResult(models: Self.parseDynamicModels(raw))
            }
            return call.value.models
        }

        /// [R19.7 BOT-OFFICIAL] `async *send(req, ctx)`. Returns the declared
        /// chunk format plus every yielded chunk (a non-streaming answer is a
        /// single chunk). Nil when the class has no send method.
        func performSend(request: URLRequest, providerId: String,
                         model: String?, deadline: Date) throws -> (format: String, chunks: [BotValue])? {
            let call = try perform(deadline: deadline) { context, _ -> SendHookResult? in
                guard let instance = self.botProviderInstance, instance.isObject,
                      let helper = context.objectForKeyedSubscript("__minisPdCallSend"),
                      !helper.isUndefined, !helper.isNull else { return nil }
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                var requestInfo: [String: Any] = [
                    "url": request.url?.absoluteString ?? "",
                    "method": request.httpMethod ?? "POST",
                    "headers": request.allHTTPHeaderFields ?? [:],
                    "body": body,
                ]
                if let model { requestInfo["model"] = model }
                let ctxInfo = self.officialContext(request: request, providerId: providerId)
                self.jsException = nil
                self.timedOut = false
                self.settled = nil
                guard let promise = helper.call(withArguments: [Self.jsonString(requestInfo), Self.jsonString(ctxInfo)]),
                      !promise.isNull, !promise.isUndefined else {
                    if let err = self.jsException {
                        throw Self.hookError(from: err, stage: "send", code: 4)
                    }
                    return nil
                }
                let payload = try self.awaitPromise(promise, context: context, stage: "send", errorCode: 4)
                guard let data = payload.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
                let format = self.botFormat ?? "openai-chat"
                if let array = parsed as? [Any] {
                    let chunks = array.compactMap { BotValue.from($0) }
                    return SendHookResult(format: format, chunks: chunks)
                }
                if parsed is NSNull { return nil }
                if let one = BotValue.from(parsed) { return SendHookResult(format: format, chunks: [one]) }
                return nil
            }
            guard let value = call.value else { return nil }
            return (value.format, value.chunks)
        }

        /// Normalizes a JS `models(ctx)` return into BotModel entries. Accepts
        /// either a bare array or `{ models: [...] }` and both the official
        /// `context` and app-internal `contextWindow` spellings.
        private static func parseDynamicModels(_ raw: Any) -> [BotModel] {
            let items: [Any]
            if let array = raw as? [Any] { items = array }
            else if let dict = raw as? [String: Any], let array = dict["models"] as? [Any] { items = array }
            else { return [] }
            var seen = Set<String>()
            var out: [BotModel] = []
            for item in items {
                guard let dict = item as? [String: Any],
                      let id = (dict["id"] ?? dict["model"]) as? String,
                      !id.isEmpty, seen.insert(id).inserted else { continue }
                var model = BotModel(id: id)
                model.name = (dict["name"] ?? dict["displayName"]) as? String
                if let n = (dict["context"] ?? dict["contextWindow"] ?? dict["context_length"]) as? NSNumber {
                    model.contextWindow = n.intValue
                }
                if let n = (dict["maxOutputTokens"] ?? dict["max_output_tokens"]) as? NSNumber {
                    model.maxOutputTokens = n.intValue
                }
                if let caps = dict["capabilities"] { model.capabilities = BotValue.from(caps) }
                out.append(model)
            }
            return out
        }

        private func runRequestHook(context: JSContext, hooks: JSValue, request: URLRequest,
                                    providerId: String) throws -> RequestHookResult {
            var updated = request
            var invoked = false
            // 1. Flat `onRequest(request)` (R19.5 contract, unchanged).
            if let fn = hooks.forProperty("onRequest"), !fn.isUndefined, !fn.isNull {
                invoked = true
                let payload = try callHook(fn: fn, arguments: [flatRequestPayload(request, providerId: providerId)], context: context,
                                           stage: "onRequest", errorCode: 4)
                if let payload {
                    guard let object = Self.parseDictionary(payload) else {
                        throw Self.invalidReturn("onRequest", code: 8)
                    }
                    try applyRequestMutation(object, to: &updated)
                }
            }
            // 2. Bot declarative `rules` (native evaluation, no extra JSContext work).
            if !botRules.isEmpty, applyRules(botRules, to: &updated, providerId: providerId) {
                invoked = true
            }
            // 3. Bot instance `onRequest(request, ctx)` — same payload/mutation
            //    contract as flat onRequest, plus `config`/`model` in the payload.
            let botRequestCall = try botHookCall(
                name: "onRequest",
                arguments: [flatRequestPayload(updated, providerId: providerId, includeConfig: true),
                            botContext(request: updated, providerId: providerId)],
                context: context, stage: "onRequest", errorCode: 4)
            if botRequestCall.invoked {
                invoked = true
                if let payload = botRequestCall.payload {
                    guard let object = Self.parseDictionary(payload) else {
                        throw Self.invalidReturn("onRequest", code: 8)
                    }
                    try applyRequestMutation(object, to: &updated)
                }
            }
            // 4. Bot instance `headers(headers, ctx)` — sees the request after
            //    flat hooks, rules and onRequest.
            if let botHeaders = try runBotHeaders(context: context, request: updated, providerId: providerId) {
                updated.allHTTPHeaderFields = botHeaders
                invoked = true
            }
            // 5. [R19.7 BOT-OFFICIAL] Documented transform methods:
            //    url/params/messages/tools/system/headers/auth. Runs after the
            //    legacy hooks so an official file and an R19.5 file that happen
            //    to declare both still compose deterministically.
            if let applied = try applyOfficialInstanceMethods(context: context, request: updated, providerId: providerId) {
                updated = applied.request
                if applied.invoked { invoked = true }
            }
            return RequestHookResult(request: updated, invoked: invoked)
        }

        /// Runs the official instance transform surface over the request and
        /// returns the rewritten request plus whether any method existed.
        /// Errors/timeouts abort (throw semantics), never silently skipped.
        private func applyOfficialInstanceMethods(context: JSContext, request: URLRequest,
                                                  providerId: String) throws -> (request: URLRequest, invoked: Bool)? {
            guard let instance = botProviderInstance, instance.isObject, !instance.isUndefined, !instance.isNull else {
                return nil
            }
            let methods = ["url", "params", "messages", "tools", "system", "headers", "auth"]
            let present = methods.filter { name in
                guard let fn = instance.forProperty(name) else { return false }
                return !fn.isUndefined && !fn.isNull
            }
            guard !present.isEmpty else { return nil }
            guard let helper = context.objectForKeyedSubscript("__minisPdCallApply"),
                  !helper.isUndefined, !helper.isNull else { return nil }
            var requestInfo: [String: Any] = [
                "url": request.url?.absoluteString ?? "",
                "method": request.httpMethod ?? "GET",
                "headers": request.allHTTPHeaderFields ?? [:],
                "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "",
            ]
            let model = Self.requestModel(request)
            if let model { requestInfo["model"] = model }
            let ctxInfo = officialContext(request: request, providerId: providerId)
            jsException = nil
            timedOut = false
            settled = nil
            let promise = helper.call(withArguments: [Self.jsonString(requestInfo), Self.jsonString(ctxInfo)])
            guard let promise else {
                if let err = jsException { throw Self.hookError(from: err, stage: "provider methods", code: 4) }
                return nil
            }
            let payload = try awaitPromise(promise, context: context, stage: "provider methods", errorCode: 4)
            guard let object = Self.parseDictionary(payload) else {
                throw Self.invalidReturn("provider methods", code: 8)
            }
            var updated = request
            if let urlString = object["url"] as? String, let parsed = URL(string: urlString), parsed.scheme != nil {
                updated.url = parsed
            }
            if let headers = object["headers"] as? [String: Any] {
                var out: [String: String] = [:]
                for (key, value) in headers {
                    if let string = value as? String { out[key] = string }
                    else if let number = value as? NSNumber { out[key] = number.stringValue }
                }
                updated.allHTTPHeaderFields = out
            }
            if let body = object["body"] as? String { updated.httpBody = Data(body.utf8) }
            return (updated, true)
        }

        private func flatRequestPayload(_ request: URLRequest, providerId: String, includeConfig: Bool = false) -> [String: Any] {
            let body: Any
            if let data = request.httpBody, let string = String(data: data, encoding: .utf8) {
                body = string
            } else {
                body = NSNull()
            }
            var payload: [String: Any] = ["url": request.url?.absoluteString ?? "", "method": request.httpMethod ?? "GET",
                                          "headers": request.allHTTPHeaderFields ?? [:], "body": body,
                                          "providerId": providerId]
            if let model = Self.requestModel(request) {
                payload["model"] = model
                payload["stream"] = Self.requestStream(request) ?? false
            }
            if includeConfig { payload["config"] = botConfig }
            return payload
        }

        private func botContext(request: URLRequest, providerId: String) -> [String: Any] {
            var requestInfo: [String: Any] = [
                "url": request.url?.absoluteString ?? "",
                "method": request.httpMethod ?? "GET",
                "headers": request.allHTTPHeaderFields ?? [:],
                "body": request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "",
            ]
            var ctx: [String: Any] = ["config": botConfig, "providerId": providerId, "request": requestInfo]
            if let model = Self.requestModel(request) {
                requestInfo["model"] = model
                ctx["request"] = requestInfo
                ctx["model"] = model
            }
            return ctx
        }

        /// [R19.7 BOT-OFFICIAL] The documented `ctx` shape:
        /// `config`, `model` `{id,name,context}`, `signal`, `thinking`,
        /// `sessionId`, `isAgentLoop`, `hasTools`, `hasImages`, `messageCount`.
        /// Values the app cannot know for a given call are omitted deliberately
        /// (never invented) so a definition's own `if` guards behave honestly.
        private func officialContext(request: URLRequest, providerId: String) -> [String: Any] {
            var ctx: [String: Any] = ["config": botConfig]
            var bodyObject: [String: Any]?
            if let data = request.httpBody, let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                bodyObject = parsed
            }
            if let modelId = bodyObject?["model"] as? String {
                var modelInfo: [String: Any] = ["id": modelId, "name": modelId]
                if let declared = botModelsForContext.first(where: { $0.id == modelId }) {
                    if let name = declared.name { modelInfo["name"] = name }
                    if let context = declared.contextWindow { modelInfo["context"] = context }
                }
                ctx["model"] = modelInfo
            }
            if let tools = bodyObject?["tools"] as? [Any] {
                ctx["hasTools"] = !tools.isEmpty
            }
            // hasImages is only asserted when a multimodal message is actually
            // present; leaving it absent lets a `when.hasImages:false` rule read
            // through to the definition's own guards rather than mis-firing.
            if Self.requestHasImages(bodyObject) { ctx["hasImages"] = true }
            if let messages = bodyObject?["messages"] as? [Any] {
                ctx["messageCount"] = messages.count
            } else if let input = bodyObject?["input"] as? [Any] {
                ctx["messageCount"] = input.count
            }
            // A definition runs inside the agent loop by construction.
            ctx["isAgentLoop"] = true
            // `signal` is a placeholder object: the worker deadline is the real
            // cancellation mechanism, and host.fetch applies it via nativeFetch.
            ctx["signal"] = ["aborted": false, "reason": NSNull()]
            return ctx
        }

        private static func requestModel(_ request: URLRequest) -> String? {
            guard let data = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return object["model"] as? String
        }

        private static func requestStream(_ request: URLRequest) -> Bool? {
            guard let data = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let b = object["stream"] as? Bool { return b }
            if let n = object["stream"] as? NSNumber { return n.boolValue }
            return nil
        }

        private func applyRequestMutation(_ object: [String: Any], to request: inout URLRequest) throws {
            if let url = object["url"] as? String {
                guard let parsed = URL(string: url) else {
                    throw NSError(domain: "ProviderDefinition", code: 5, userInfo: [NSLocalizedDescriptionKey: pdLocalized("Definition returned invalid URL")])
                }
                request.url = parsed
            }
            if let method = object["method"] as? String { request.httpMethod = method }
            if let newHeaders = object["headers"] as? [String: Any] {
                var out: [String: String] = [:]
                for (key, value) in newHeaders {
                    if let string = value as? String { out[key] = string }
                    else if let number = value as? NSNumber { out[key] = number.stringValue }
                    else if value is NSNull { continue }
                    else { out[key] = "\(value)" }
                }
                request.allHTTPHeaderFields = out
            }
            if let newBody = object["body"] as? String { request.httpBody = Data(newBody.utf8) }
        }

        /// Calls a Bot instance hook (`onRequest` / `onResponse` / `onStreamEvent`).
        /// Returns `invoked: false` when the registered instance does not define
        /// the method. A constructor failure surfaces as code 3 (timeout → 7) so
        /// a broken Bot class aborts instead of silently dropping its logic.
        private func botHookCall(name: String, arguments: [Any], context: JSContext,
                                 stage: String, errorCode: Int) throws -> (invoked: Bool, payload: String?) {
            guard let instance = botProviderInstance, instance.isObject, !instance.isUndefined, !instance.isNull else {
                if let error = botInstanceError {
                    if botInstanceTimedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
                    throw NSError(domain: "ProviderDefinition", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: pdLocalizedFormat("Provider class failed to initialize: %@", error)])
                }
                return (false, nil)
            }
            guard let fn = instance.forProperty(name), !fn.isUndefined, !fn.isNull else { return (false, nil) }
            let payload = try callHook(fn: fn, arguments: arguments, context: context, stage: stage, errorCode: errorCode)
            return (true, payload)
        }

        /// Bot class `headers(headers, ctx)` shim. Returns nil when the
        /// registered instance has no headers method; constructor errors and
        /// JS/timeout failures abort the request rather than silently dropping
        /// the provider's header transformation.
        private func runBotHeaders(context: JSContext, request: URLRequest, providerId: String) throws -> [String: String]? {
            if let instance = botProviderInstance, instance.isObject, !instance.isUndefined, !instance.isNull {
                let headers = request.allHTTPHeaderFields ?? [:]
                let bodyString: String
                if let data = request.httpBody, let string = String(data: data, encoding: .utf8) { bodyString = string } else { bodyString = "" }
                var requestInfo: [String: Any] = ["url": request.url?.absoluteString ?? "", "method": request.httpMethod ?? "GET",
                                                  "headers": headers, "body": bodyString]
                if let model = Self.requestModel(request) { requestInfo["model"] = model }
                let ctxInfo: [String: Any] = ["config": botConfig, "providerId": providerId, "request": requestInfo]
                guard let helper = context.objectForKeyedSubscript("__minisPdCallBotHeaders") else { return nil }
                jsException = nil
                timedOut = false
                let raw = helper.call(withArguments: [Self.jsonString(headers), Self.jsonString(ctxInfo)])
                if let err = jsException { throw Self.hookError(from: err, stage: "headers", code: 4) }
                if timedOut { throw ProviderDefinitionRuntime.timeoutError("headers") }
                guard let raw else { return nil }
                let text = raw.toString() ?? "null"
                if text == "null" { return nil }
                guard let data = text.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw Self.invalidReturn("headers", code: 8)
                }
                var out: [String: String] = [:]
                for (key, value) in dict {
                    if let string = value as? String { out[key] = string }
                    else if let number = value as? NSNumber { out[key] = number.stringValue }
                    else if value is NSNull { continue }
                    else { out[key] = "\(value)" }
                }
                return out
            }
            if let error = botInstanceError {
                if botInstanceTimedOut { throw ProviderDefinitionRuntime.timeoutError("headers") }
                throw NSError(domain: "ProviderDefinition", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: pdLocalizedFormat("Provider class failed to initialize: %@", error)])
            }
            return nil
        }

        private static func jsonString(_ object: Any) -> String {
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let string = String(data: data, encoding: .utf8) else { return "{}" }
            return string
        }

        private func runResponseHook(context: JSContext, hooks: JSValue, response: HookResponse,
                                     providerId: String) throws -> ResponseHookResult {
            var out = response
            var invoked = false
            if let fn = hooks.forProperty("onResponse"), !fn.isUndefined, !fn.isNull {
                invoked = true
                let input: [String: Any] = ["url": response.urlString, "status": response.statusCode,
                                            "headers": response.headers, "body": response.bodyString,
                                            "providerId": providerId, "streaming": false]
                let payload = try callHook(fn: fn, arguments: [input], context: context,
                                           stage: "onResponse", errorCode: 8)
                if let payload {
                    guard let object = Self.parseDictionary(payload) else { throw Self.invalidReturn("onResponse", code: 8) }
                    try applyResponseMutation(object, to: &out)
                }
            }
            // Bot instance `onResponse(response, ctx)` (same subset contract).
            let botInput: [String: Any] = ["url": out.urlString, "status": out.statusCode,
                                           "headers": out.headers, "body": out.bodyString,
                                           "providerId": providerId, "streaming": false, "config": botConfig]
            let botCtx: [String: Any] = ["config": botConfig, "providerId": providerId,
                                         "response": ["url": out.urlString, "status": out.statusCode,
                                                      "headers": out.headers, "body": out.bodyString]]
            let botCall = try botHookCall(name: "onResponse", arguments: [botInput, botCtx],
                                          context: context, stage: "onResponse", errorCode: 8)
            if botCall.invoked {
                invoked = true
                if let payload = botCall.payload {
                    guard let object = Self.parseDictionary(payload) else { throw Self.invalidReturn("onResponse", code: 8) }
                    try applyResponseMutation(object, to: &out)
                }
            }
            return ResponseHookResult(response: out, originalStatus: response.statusCode, invoked: invoked)
        }

        private func applyResponseMutation(_ object: [String: Any], to out: inout HookResponse) throws {
            if let number = object["status"] as? NSNumber {
                let status = number.intValue
                guard (100...599).contains(status) else { throw Self.invalidReturn("onResponse status", code: 8) }
                out.statusCode = status
            }
            if let headers = object["headers"] as? [String: Any] {
                var normalized: [String: String] = [:]
                for (key, value) in headers {
                    if let string = value as? String { normalized[key] = string }
                    else if let number = value as? NSNumber { normalized[key] = number.stringValue }
                }
                out.headers = normalized
            } else if let headers = object["headers"] as? [String: String] {
                out.headers = headers
            }
            if let body = object["body"] as? String { out.bodyString = body }
        }

        private func runStreamHook(context: JSContext, hooks: JSValue, line: String,
                                   providerId: String, urlString: String, statusCode: Int) throws -> StreamHookResult {
            var current: String? = nil
            var invoked = false
            if let fn = hooks.forProperty("onStreamEvent"), !fn.isUndefined, !fn.isNull {
                invoked = true
                let input: [String: Any] = ["providerId": providerId, "url": urlString, "status": statusCode, "line": line]
                let payload = try callHook(fn: fn, arguments: [input], context: context,
                                           stage: "onStreamEvent", errorCode: 8)
                if let payload { current = try Self.streamLine(from: payload) }
            }
            let effectiveLine = current ?? line
            let botInput: [String: Any] = ["providerId": providerId, "url": urlString, "status": statusCode,
                                           "line": effectiveLine, "config": botConfig]
            let botCtx: [String: Any] = ["config": botConfig, "providerId": providerId,
                                         "event": ["url": urlString, "status": statusCode, "line": effectiveLine]]
            let botCall = try botHookCall(name: "onStreamEvent", arguments: [botInput, botCtx],
                                          context: context, stage: "onStreamEvent", errorCode: 8)
            if botCall.invoked {
                invoked = true
                if let payload = botCall.payload { current = try Self.streamLine(from: payload) }
            }
            return StreamHookResult(line: current, invoked: invoked)
        }

        private static func streamLine(from payload: String) throws -> String? {
            if let dict = Self.parseDictionary(payload) {
                if let line = dict["line"] as? String { return line }
                if dict["line"] is NSNull { return nil }
                throw Self.invalidReturn("onStreamEvent", code: 8)
            }
            if let data = payload.data(using: .utf8),
               let string = try? JSONDecoder().decode(String.self, from: data) {
                return string
            }
            throw Self.invalidReturn("onStreamEvent", code: 8)
        }

        // MARK: - Bot Declarative Rules Engine (R19.6)

        /// Applies declarative `rules` to a request. Rules only touch JSON object
        /// bodies (`default`/`set`/`remove`); header actions also work for
        /// non-JSON bodies. Returns true when the request actually changed.
        private func applyRules(_ rules: [BotRule], to request: inout URLRequest, providerId: String) -> Bool {
            var headers = request.allHTTPHeaderFields ?? [:]
            var bodyObject: [String: Any]?
            var bodyIsJSON = false
            if let data = request.httpBody, !data.isEmpty {
                if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    bodyObject = parsed
                    bodyIsJSON = true
                }
            } else {
                bodyIsJSON = true
            }
            var bodyChanged = false
            var headersChanged = false
            for rule in rules {
                let model = bodyObject?["model"] as? String
                guard Self.ruleMatches(rule.when, model: model, request: request,
                                       headers: headers, body: bodyObject, providerId: providerId,
                                       config: botConfig, hasImages: Self.requestHasImages(bodyObject)) else { continue }
                if bodyIsJSON {
                    if var body = bodyObject {
                        var mutated = false
                        if let set = rule.set {
                            for (path, value) in set {
                                Self.setPath(&body, path: path, value: value.anyValue)
                                mutated = true
                            }
                        }
                        if let defaults = rule.defaults {
                            for (path, value) in defaults where !Self.hasPath(body, path: path) || Self.isNullAtPath(body, path: path) {
                                Self.setPath(&body, path: path, value: value.anyValue)
                                mutated = true
                            }
                        }
                        // [R19.7 BOT-OFFICIAL] rename: move value to its new path.
                        // Official example: rename { max_tokens: 'max_completion_tokens' }.
                        if let rename = rule.rename {
                            for (from, to) in rename {
                                guard let value = Self.valueAtPath(body, path: from) else { continue }
                                Self.setPath(&body, path: to, value: value)
                                _ = Self.removePath(&body, path: from)
                                mutated = true
                            }
                        }
                        if let remove = rule.remove {
                            for path in remove where Self.removePath(&body, path: path) { mutated = true }
                        }
                        if mutated { bodyObject = body; bodyChanged = true }
                    } else if rule.set != nil || rule.defaults != nil {
                        var body: [String: Any] = [:]
                        if let set = rule.set {
                            for (path, value) in set { Self.setPath(&body, path: path, value: value.anyValue) }
                        }
                        if let defaults = rule.defaults {
                            for (path, value) in defaults where !Self.hasPath(body, path: path) {
                                Self.setPath(&body, path: path, value: value.anyValue)
                            }
                        }
                        if !body.isEmpty { bodyObject = body; bodyChanged = true }
                    }
                }
                if let ruleHeaders = rule.headers {
                    for (name, value) in ruleHeaders {
                        if case .null = value {
                            if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                                headers.removeValue(forKey: existing)
                                headersChanged = true
                            }
                        } else if let string = value.stringValue {
                            if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), existing != name {
                                headers.removeValue(forKey: existing)
                            }
                            if headers[name] != string {
                                headers[name] = string
                                headersChanged = true
                            }
                        }
                    }
                }
                if rule.stop == true { break }
            }
            if bodyChanged, let bodyObject,
               let data = try? JSONSerialization.data(withJSONObject: bodyObject, options: []) {
                request.httpBody = data
            }
            if headersChanged { request.allHTTPHeaderFields = headers }
            return bodyChanged || headersChanged
        }

        /// [R19.7 BOT-OFFICIAL] `when` evaluation. Supported keys:
        /// `model` (glob/array), `providerId`, `url` (glob), `method`, `stream`,
        /// `headers` (name→glob), `body` (dotted path→value/glob), and the
        /// official additions `hasTools` (bool; request carries a non-empty
        /// `tools`), `hasImages` (bool; any message content part is an image),
        /// `isAgentLoop` (bool), `thinking` (string/array) and `config.<field>`
        /// (value/glob compared against the effective definition config).
        /// Unknown keys are ignored for forward compatibility.
        private static func ruleMatches(_ when: BotValue?, model: String?, request: URLRequest,
                                        headers: [String: String], body: [String: Any]?,
                                        providerId: String, config: [String: Any],
                                        hasImages: Bool) -> Bool {
            guard let when else { return true }
            guard let cond = when.objectValue, !cond.isEmpty else { return true }
            let hasTools: Bool = {
                guard let tools = body?["tools"] as? [Any] else { return false }
                return !tools.isEmpty
            }()
            for (key, expected) in cond {
                switch key.lowercased() {
                case "model":
                    guard let model, matchesAny(expected, model, glob: true, caseInsensitive: true) else { return false }
                case "providerid":
                    guard matchesAny(expected, providerId, glob: false, caseInsensitive: false) else { return false }
                case "url":
                    guard let url = request.url?.absoluteString,
                          matchesAny(expected, url, glob: true, caseInsensitive: true) else { return false }
                case "method":
                    guard matchesAny(expected, request.httpMethod ?? "GET", glob: false, caseInsensitive: true) else { return false }
                case "stream":
                    guard let want = expected.boolValue, want == ((requestStream(request)) ?? false) else { return false }
                case "headers":
                    guard let wanted = expected.objectValue else { return false }
                    for (name, pattern) in wanted {
                        guard let actual = headers.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value,
                              matchesAny(pattern, actual, glob: true, caseInsensitive: true) else { return false }
                    }
                case "body":
                    guard let wanted = expected.objectValue else { return false }
                    for (path, pattern) in wanted {
                        guard let actual = valueAtPath(body, path: path), valueMatches(pattern, actual) else { return false }
                    }
                case "hastools":
                    guard let want = expected.boolValue, want == hasTools else { return false }
                case "hasimages":
                    guard let want = expected.boolValue, want == hasImages else { return false }
                case "isagentloop":
                    // A definition only ever runs inside the agent loop, so the
                    // honest value here is true; expose it for rule symmetry.
                    guard let want = expected.boolValue, want == true else { return false }
                case "thinking":
                    // Thinking level is not carried on the HTTP request; a rule
                    // that requires a specific level cannot be proven, so it does
                    // not match rather than matching everything.
                    if case .null = expected { continue }
                    return false
                default:
                    if key.lowercased().hasPrefix("config.") {
                        let field = String(key.dropFirst("config.".count))
                        guard let actual = config[field], valueMatches(expected, actual) else { return false }
                    }
                    // Unknown condition keys are ignored for forward compatibility.
                }
            }
            return true
        }

        private static func matchesAny(_ expected: BotValue, _ actual: String,
                                       glob: Bool, caseInsensitive: Bool) -> Bool {
            func one(_ pattern: String) -> Bool {
                glob ? globMatch(pattern, actual, caseInsensitive: caseInsensitive)
                     : (caseInsensitive ? pattern.caseInsensitiveCompare(actual) == .orderedSame : pattern == actual)
            }
            switch expected {
            case .string(let s): return one(s)
            case .number(let n): return one(n.rounded() == n ? String(Int(n)) : String(n))
            case .bool(let b): return one(b ? "true" : "false")
            case .array(let items): return items.contains { matchesAny($0, actual, glob: glob, caseInsensitive: caseInsensitive) }
            default: return false
            }
        }

        private static func valueMatches(_ pattern: BotValue, _ actual: Any) -> Bool {
            switch pattern {
            case .null: return actual is NSNull
            case .bool(let b):
                if let n = actual as? NSNumber { return n.boolValue == b }
                return (actual as? Bool) == b
            case .number(let n):
                if let num = actual as? NSNumber { return num.doubleValue == n }
                if let s = actual as? String { return Double(s) == n }
                return false
            case .string(let s):
                if let a = actual as? String { return globMatch(s, a) }
                if let n = actual as? NSNumber { return globMatch(s, n.stringValue) }
                return false
            default:
                return false
            }
        }

        /// [R19.7 BOT-OFFICIAL] `when.hasImages`: true when any message content
        /// is a multimodal part array containing an image part (OpenAI/Anthropic
        /// `{type:"image"}` or `{type:"image_url"}`), or a bare image URL field.
        private static func requestHasImages(_ body: [String: Any]?) -> Bool {
            guard let body else { return false }
            func partIsImage(_ part: Any) -> Bool {
                guard let dict = part as? [String: Any] else { return false }
                if let type = dict["type"] as? String {
                    let t = type.lowercased()
                    if t == "image" || t == "image_url" || t == "input_image" { return true }
                }
                if dict["image_url"] != nil || dict["image"] != nil { return true }
                return false
            }
            func contentHasImage(_ content: Any?) -> Bool {
                if let parts = content as? [Any] { return parts.contains(where: partIsImage) }
                return false
            }
            if let messages = body["messages"] as? [[String: Any]] {
                for message in messages where contentHasImage(message["content"]) { return true }
            }
            // OpenAI Responses shape: `input` may be an array of items.
            if let input = body["input"] as? [[String: Any]] {
                for item in input where contentHasImage(item["content"]) { return true }
            }
            return false
        }

        private static func globMatch(_ pattern: String, _ text: String, caseInsensitive: Bool = true) -> Bool {
            let p = Array(pattern), t = Array(text)
            var dp = Array(repeating: Array(repeating: false, count: t.count + 1), count: p.count + 1)
            dp[0][0] = true
            if !p.isEmpty {
                for i in 1...p.count where p[i - 1] == "*" { dp[i][0] = dp[i - 1][0] }
            }
            if !t.isEmpty && !p.isEmpty {
                for i in 1...p.count {
                    for j in 1...t.count {
                        let pc = p[i - 1], tc = t[j - 1]
                        let equal = caseInsensitive
                            ? String(pc).lowercased() == String(tc).lowercased()
                            : pc == tc
                        if pc == "*" {
                            dp[i][j] = dp[i - 1][j] || dp[i][j - 1]
                        } else if pc == "?" || equal {
                            dp[i][j] = dp[i - 1][j - 1]
                        }
                    }
                }
            }
            return dp[p.count][t.count]
        }

        private static func pathComponents(_ path: String) -> [String] {
            path.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        }

        private static func valueAtPath(_ body: [String: Any]?, path: String) -> Any? {
            var current: Any? = body
            for part in pathComponents(path) {
                guard let dict = current as? [String: Any], let next = dict[part] else { return nil }
                current = next
            }
            return current
        }

        private static func hasPath(_ body: [String: Any], path: String) -> Bool {
            valueAtPath(body, path: path) != nil
        }

        private static func isNullAtPath(_ body: [String: Any], path: String) -> Bool {
            valueAtPath(body, path: path) is NSNull
        }

        private static func setPath(_ body: inout [String: Any], path: String, value: Any) {
            let parts = pathComponents(path)
            guard let first = parts.first else { return }
            if parts.count == 1 {
                body[first] = value
                return
            }
            var child = body[first] as? [String: Any] ?? [:]
            setPath(&child, path: parts.dropFirst().joined(separator: "."), value: value)
            body[first] = child
        }

        private static func removePath(_ body: inout [String: Any], path: String) -> Bool {
            let parts = pathComponents(path)
            guard let first = parts.first else { return false }
            if parts.count == 1 {
                return body.removeValue(forKey: first) != nil
            }
            guard var child = body[first] as? [String: Any] else { return false }
            let removed = removePath(&child, path: parts.dropFirst().joined(separator: "."))
            if removed { body[first] = child }
            return removed
        }

        private func callHook(fn: JSValue, arguments: [Any], context: JSContext,
                              stage: String, errorCode: Int) throws -> String? {
            jsException = nil
            settled = nil
            let raw = fn.call(withArguments: arguments)
            if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
            if let err = jsException {
                throw Self.hookError(from: err, stage: stage, code: errorCode)
            }
            if raw == nil, let err = context.exception?.toString() {
                throw Self.hookError(from: err, stage: stage, code: errorCode)
            }
            guard let raw else { return nil }
            context.setObject(raw, forKeyedSubscript: "__minisPdRawResult" as NSString)
            _ = context.evaluateScript("__minisPdStartHook(__minisPdRawResult);")
            if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
            if let err = jsException {
                throw Self.hookError(from: err, stage: stage, code: errorCode)
            }
            while settled == nil {
                if Date() >= callDeadline {
                    throw ProviderDefinitionRuntime.timeoutError(stage)
                }
                _ = context.evaluateScript("void 0")
                if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
                if let err = jsException {
                    throw Self.hookError(from: err, stage: stage, code: errorCode)
                }
                if settled == nil { Thread.sleep(forTimeInterval: 0.001) }
            }
            let result = settled!
            settled = nil
            if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
            if result.status == "err" {
                throw Self.hookError(from: result.payload, stage: stage, code: errorCode)
            }
            if result.payload == "null" { return nil }
            return result.payload
        }

        /// [R19.7 BOT-OFFICIAL] Awaits a JS promise while pumping the JSContext
        /// run loop. Mirrors `callHook`'s settle/deadline semantics so async
        /// instance methods and `send()` generators cannot hang a worker.
        private func awaitPromise(_ promise: JSValue, context: JSContext,
                                  stage: String, errorCode: Int) throws -> String {
            context.setObject(promise, forKeyedSubscript: "__minisPdRawResult" as NSString)
            _ = context.evaluateScript("__minisPdStartHook(__minisPdRawResult);")
            if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
            if let err = jsException {
                throw Self.hookError(from: err, stage: stage, code: errorCode)
            }
            while settled == nil {
                if Date() >= callDeadline {
                    throw ProviderDefinitionRuntime.timeoutError(stage)
                }
                _ = context.evaluateScript("void 0")
                if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
                if let err = jsException {
                    throw Self.hookError(from: err, stage: stage, code: errorCode)
                }
                if settled == nil { Thread.sleep(forTimeInterval: 0.001) }
            }
            let result = settled!
            settled = nil
            if timedOut { throw ProviderDefinitionRuntime.timeoutError(stage) }
            if result.status == "err" {
                throw Self.hookError(from: result.payload, stage: stage, code: errorCode)
            }
            return result.payload
        }

        // MARK: - [R19.7 BOT-OFFICIAL] host.* bridges

        /// Per-provider scratch store key. Values survive process restarts
        /// (UserDefaults) but are namespaced by provider *and* definition so
        /// two installed files cannot observe each other.
        private func storeKey(_ key: String) -> String {
            "modelProviderDefinition.store.\(definition.id).\(key)"
        }

        private func nativeStoreGet(key: String) -> String? {
            let value = UserDefaults.standard.string(forKey: storeKey(key))
            guard let value, value.utf8.count <= 65_536 else { return nil }
            return value
        }

        private func nativeStoreSet(key: String, value: String) {
            // Official limit is 64 KB in total for one provider's store; enforce
            // per entry so a runaway script cannot grow UserDefaults unbounded.
            guard value.utf8.count <= 65_536 else { return }
            UserDefaults.standard.set(value, forKey: storeKey(key))
        }

        private func nativeStoreDelete(key: String) {
            UserDefaults.standard.removeObject(forKey: storeKey(key))
        }

        /// `host.supports(name)`: only capabilities this app genuinely provides
        /// return true. Deliberately excludes `browser` and any unimplemented
        /// host API so a definition takes its documented fallback path.
        static func hostSupports(_ name: String) -> Bool {
            switch name {
            case "host.fetch", "host.store", "host.sleep", "host.uuid", "host.now",
                 "host.crypto", "host.crypto.sha256", "host.crypto.hmacSHA256",
                 "host.base64", "host.base64.encode", "host.base64.decode",
                 "console.log", "signal", "models", "send":
                return true
            case "browser", "host.browser", "require", "import", "websocket", "files":
                return false
            default:
                return false
            }
        }

        static func sha256Hex(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        static func hmacSHA256Hex(data: String, key: String) -> String {
            let symmetric = SymmetricKey(data: Data(key.utf8))
            let mac = HMAC<SHA256>.authenticationCode(for: Data(data.utf8), using: symmetric)
            return mac.map { String(format: "%02x", $0) }.joined()
        }

        private func nativeFetch(urlString: String, optionsJSON: String) -> NSDictionary {
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                return NSDictionary(dictionary: ["error": pdLocalized("fetch only supports http/https URLs")])
            }
            var method = "GET"
            var headers: [String: String] = [:]
            var bodyData: Data?
            if let data = optionsJSON.data(using: .utf8),
               let options = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let m = options["method"] as? String, !m.isEmpty { method = m.uppercased() }
                if let h = options["headers"] as? [String: Any] {
                    for (key, value) in h {
                        if let string = value as? String { headers[key] = string }
                    }
                }
                if let body = options["body"] {
                    if let string = body as? String { bodyData = Data(string.utf8) }
                }
            }
            let remaining = max(0.05, min(15, callDeadline.timeIntervalSinceNow))
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = remaining
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            if let bodyData {
                request.httpBody = bodyData
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
                }
            }
            do {
                let data: Data
                let response: URLResponse
                if let fetchHandler {
                    (data, response) = try fetchHandler(request, remaining)
                } else {
                    (data, response) = try Self.performHostFetch(request, timeout: remaining)
                }
                guard data.count <= 2_000_000 else {
                    return NSDictionary(dictionary: ["error": pdLocalized("fetch response is too large (limit 2 MB)")])
                }
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let responseHeaders = http.map { ProviderDefinitionRuntime.httpHeaders(from: $0) } ?? [:]
                let payload: [String: Any] = [
                    "ok": (200..<300).contains(status),
                    "status": status,
                    "statusText": HTTPURLResponse.localizedString(forStatusCode: status),
                    "url": http?.url?.absoluteString ?? url.absoluteString,
                    "headers": responseHeaders,
                    "body": String(decoding: data, as: UTF8.self),
                ]
                return payload as NSDictionary
            } catch {
                return NSDictionary(dictionary: ["error": error.localizedDescription])
            }
        }

        private static func performHostFetch(_ request: URLRequest, timeout: TimeInterval) throws -> (Data, URLResponse) {
            let config = URLSessionConfiguration.ephemeral
            let capped = max(0.1, min(15, timeout))
            config.timeoutIntervalForRequest = capped
            config.timeoutIntervalForResource = capped
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: config)
            let semaphore = DispatchSemaphore(value: 0)
            let box = HookResultBox<(Data, URLResponse)>()
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    box.set(.failure(error))
                } else if let response {
                    box.set(.success((data ?? Data(), response)))
                } else {
                    box.set(.failure(NSError(domain: "ProviderDefinition", code: 7,
                                             userInfo: [NSLocalizedDescriptionKey: pdLocalized("fetch returned no response")])))
                }
                semaphore.signal()
            }
            task.resume()
            if semaphore.wait(timeout: .now() + capped) == .timedOut {
                task.cancel()
                session.invalidateAndCancel()
                throw ProviderDefinitionRuntime.timeoutError("fetch")
            }
            session.finishTasksAndInvalidate()
            guard let result = box.take() else {
                throw ProviderDefinitionRuntime.timeoutError("fetch")
            }
            return try result.get()
        }

        private static func parseDictionary(_ payload: String) -> [String: Any]? {
            guard let data = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return object
        }

        private static func invalidReturn(_ stage: String, code: Int) -> NSError {
            NSError(domain: "ProviderDefinition", code: code,
                    userInfo: [NSLocalizedDescriptionKey: pdLocalizedFormat("%@ returned an unsupported value", stage)])
        }

        private static func hookError(from message: String, stage: String, code: Int) -> NSError {
            if message.contains("__MINIS_PROVIDER_DEFINITION_TIMEOUT__") {
                return ProviderDefinitionRuntime.timeoutError(stage)
            }
            return NSError(domain: "ProviderDefinition", code: code,
                           userInfo: [NSLocalizedDescriptionKey: pdLocalizedFormat("%@ failed: %@", stage, message)])
        }
    }

    // MARK: - JS Preamble & Loop Instrumentation

    /// [R19.7 BOT-OFFICIAL] Preamble defining the official Minis Bot provider
    /// definition surface (`Provider` / `OpenAIProvider` /
    /// `OpenAIResponsesProvider` / `AnthropicProvider` / `GeminiProvider`,
    /// `registerProvider`, `ProviderError`, `host.*`) alongside the R19.5
    /// self-defined contract (`onRequest` / `onResponse` / `onStreamEvent` /
    /// global `fetch`), which is kept unchanged for already-installed files.
    ///
    /// The native side injects `__minisPd*` blocks before this script runs. No
    /// definition code executes here; declarations only.
    private static let jsPreamble = #"""
    var __minisPdNativeDateNow = Date.now;
    function __minisPdTick() {
      if (__minisPdNativeDateNow() > Number(__minisPdDeadlineMs())) {
        __minisPdNoteTimeout();
        return false;
      }
      return true;
    }
    function __minisPdBlockedDynamicCode() {
      throw new Error(__minisPdLocalizeNative("Dynamic code evaluation is disabled in provider definitions"));
    }
    try { globalThis.eval = __minisPdBlockedDynamicCode; } catch (e) {}
    try { globalThis.Function = __minisPdBlockedDynamicCode; } catch (e) {}
    try { Function.prototype.constructor = __minisPdBlockedDynamicCode; } catch (e) {}
    try { Object.defineProperty(Object.getPrototypeOf(async function(){}), "constructor", {value: __minisPdBlockedDynamicCode, writable: false, configurable: false}); } catch (e) {}
    try { Object.defineProperty(Object.getPrototypeOf(function*(){}), "constructor", {value: __minisPdBlockedDynamicCode, writable: false, configurable: false}); } catch (e) {}

    // [R19.7 BOT-OFFICIAL] Base classes. A definition extends one of these and
    // calls registerProvider(X). The constructor receives the effective config
    // so subclasses may read `this.config` as well as `ctx.config`.
    class Provider {
      constructor(config) { this.config = (config && typeof config === "object") ? config : {}; }
    }
    class OpenAIProvider extends Provider {}
    class OpenAIResponsesProvider extends Provider {}
    class AnthropicProvider extends Provider {}
    class GeminiProvider extends Provider {}
    var OpenAICompatibleProvider = OpenAIProvider;

    // [R19.7 BOT-OFFICIAL] `new ProviderError({ status, body })` is how a
    // definition reports an HTTP failure to the app.
    function ProviderError(info) {
      var m = (info && typeof info === "object") ? info : { message: String(info == null ? "" : info) };
      this.name = "ProviderError";
      this.message = m.message || ("provider error" + (m.status != null ? " " + m.status : ""));
      this.status = m.status;
      this.body = m.body;
      this.reason = m.reason;
      this.stack = (new Error(this.message)).stack;
    }
    ProviderError.prototype = Object.create(Error.prototype);
    ProviderError.prototype.constructor = ProviderError;

    // [R19.5 legacy] Raw fetch response: text()/json() are functions.
    function __minisPdMakeResponse(raw) {
      if (!raw || raw.error) {
        throw new Error(raw && raw.error ? String(raw.error) : __minisPdLocalizeNative("fetch failed"));
      }
      var body = raw.body == null ? "" : String(raw.body);
      return {
        ok: !!raw.ok,
        status: Number(raw.status || 0),
        statusText: String(raw.statusText || ""),
        url: String(raw.url || ""),
        headers: raw.headers || {},
        body: body,
        text: function() { return Promise.resolve(body); },
        json: function() {
          try { return Promise.resolve(JSON.parse(body)); }
          catch (e) { return Promise.reject(e); }
        }
      };
    }
    function fetch(url, options) {
      try {
        var raw = __minisPdFetchNative(String(url), JSON.stringify(options === undefined ? {} : options));
        return Promise.resolve(__minisPdMakeResponse(raw));
      } catch (e) {
        return Promise.reject(e);
      }
    }

    // [R19.7 BOT-OFFICIAL] host.fetch response: `status`/`ok`/`headers`/
    // `text`/`json` are properties (not functions); `lines()`/`events()`/
    // `readText()` return promises/async iterators, as the official recipe
    // documents. `json` is lazily parsed so a malformed body rejects only when
    // accessed, matching a JSON getter on a Response-like object.
    function __minisPdRawResponse(raw) {
      if (!raw || raw.error) {
        throw new Error(raw && raw.error ? String(raw.error) : __minisPdLocalizeNative("fetch failed"));
      }
      var body = raw.body == null ? "" : String(raw.body);
      var resp = {
        ok: !!raw.ok,
        status: Number(raw.status || 0),
        statusText: String(raw.statusText || ""),
        url: String(raw.url || ""),
        headers: raw.headers || {},
        text: body,
        readText: function() { return Promise.resolve(body); },
        lines: function() {
          return (async function*() {
            var arr = body.split(/\r?\n/);
            for (var i = 0; i < arr.length; i++) { yield arr[i]; }
          })();
        },
        events: function() {
          return (async function*() {
            var blocks = body.split(/\r?\n\r?\n/);
            for (var i = 0; i < blocks.length; i++) {
              var block = blocks[i];
              if (!block) continue;
              var ev = { data: "", event: "message", id: null, retry: null };
              var ls = block.split(/\r?\n/);
              for (var j = 0; j < ls.length; j++) {
                var line = ls[j];
                if (!line || line.charAt(0) === ":") continue;
                var idx = line.indexOf(":");
                var field = idx < 0 ? line : line.slice(0, idx);
                var val = idx < 0 ? "" : line.slice(idx + 1);
                if (val.charAt(0) === " ") val = val.slice(1);
                if (field === "data") ev.data = ev.data ? (ev.data + "\n" + val) : val;
                else if (field === "event") ev.event = val;
                else if (field === "id") ev.id = val;
                else if (field === "retry") ev.retry = Number(val);
              }
              yield ev;
            }
          })();
        }
      };
      Object.defineProperty(resp, "json", {
        get: function() { return JSON.parse(body); },
        enumerable: true
      });
      return resp;
    }
    // [R19.7 BOT-OFFICIAL] The documented host surface. Anything the app does
    // not implement must fail loudly (see `host.supports`) rather than pretend
    // to work.
    var host = {
      fetch: function(url, options) {
        try {
          var opts = (options === undefined || options === null) ? {} : options;
          var raw = __minisPdFetchNative(String(url), JSON.stringify(opts));
          return Promise.resolve(__minisPdRawResponse(raw));
        } catch (e) {
          return Promise.reject(e);
        }
      },
      store: {
        get: function(key) {
          var s = __minisPdStoreGet(String(key));
          if (s === null || s === undefined) return undefined;
          try { return JSON.parse(String(s)); } catch (e) { return String(s); }
        },
        set: function(key, value) {
          var s;
          try { s = JSON.stringify(value === undefined ? null : value); } catch (e) { s = String(value); }
          __minisPdStoreSet(String(key), s === undefined ? "null" : s);
        },
        remove: function(key) { __minisPdStoreDelete(String(key)); },
        "delete": function(key) { __minisPdStoreDelete(String(key)); }
      },
      sleep: function(ms) { __minisPdSleepNative(Number(ms) || 0); return Promise.resolve(); },
      uuid: function() { return String(__minisPdUuidNative()); },
      now: function() { return __minisPdNativeDateNow(); },
      crypto: {
        sha256: function(data) { return String(__minisPdSha256Native(String(data))); },
        hmacSHA256: function(data, key) { return String(__minisPdHmacSha256Native(String(data), String(key))); }
      },
      base64: {
        encode: function(data) { return String(__minisPdBase64EncodeNative(String(data))); },
        decode: function(data) { return String(__minisPdBase64DecodeNative(String(data))); }
      },
      supports: function(name) { return !!__minisPdSupportsNative(String(name)); }
    };

    // [R19.7 BOT-OFFICIAL] ctx normalization: the recipe's `ctx.config`,
    // `ctx.model`, `ctx.signal`, `ctx.thinking`, `ctx.sessionId`,
    // `ctx.isAgentLoop`, `ctx.hasTools`, `ctx.hasImages`, `ctx.messageCount`.
    // A definition must always receive an object even when the app has only
    // part of the context (e.g. a models() call before any chat request).
    function __minisPdMakeCtx(raw) {
      var ctx = (raw && typeof raw === "object") ? raw : {};
      if (!ctx.config || typeof ctx.config !== "object") ctx.config = {};
      if (!ctx.signal) {
        ctx.signal = { aborted: false, reason: null,
                       addEventListener: function() {}, removeEventListener: function() {},
                       throwIfAborted: function() {} };
      }
      return ctx;
    }

    var __minisPdActiveProviderClass = null;
    var __minisPdBotInstance = null;
    var __minisPdBotInstanceError = null;
    var __minisPdBotRegisteredCount = 0;
    function registerProvider(cls) {
      if (typeof cls === "function") {
        __minisPdBotRegisteredCount++;
        if (!__minisPdActiveProviderClass) { __minisPdActiveProviderClass = cls; }
      }
    }

    // [R19.5/R19.6 legacy] headers(headers, ctx) shim used by the flat-hook
    // path; now also awaits a promise returned by a definition.
    function __minisPdCallBotHeaders(headersJson, ctxJson) {
      var instance = __minisPdBotInstance;
      if (!instance || typeof instance.headers !== "function") return null;
      var headers = JSON.parse(String(headersJson));
      var ctx = __minisPdMakeCtx(JSON.parse(String(ctxJson)));
      try {
        var result = instance.headers(headers, ctx);
        if (result && typeof result.then === "function") {
          return result.then(function(r) {
            var out = (r === undefined || r === null) ? headers : r;
            var s = JSON.stringify(out === undefined ? null : out);
            return typeof s === "string" ? s : "null";
          });
        }
        var out2 = (result === undefined || result === null) ? headers : result;
        var s2 = JSON.stringify(out2 === undefined ? null : out2);
        return typeof s2 === "string" ? s2 : "null";
      } catch (e) { return Promise.reject(e); }
    }

    // [R19.7 BOT-OFFICIAL] Instance transform methods. Each receives the
    // current value and ctx and returns the new value (or a promise). The
    // app calls them before sending: url → params/messages/tools/system →
    // headers → auth, then sends. `req.body` may be a JSON object (openai
    // formats) or a plain string (anthropic/gemini); only object bodies have
    // their partitions replaced.
    async function __minisPdApplyInstanceMethods(requestJson, ctxJson) {
      var inst = __minisPdBotInstance;
      var req = JSON.parse(String(requestJson));
      var ctx = __minisPdMakeCtx(JSON.parse(String(ctxJson)));
      if (!inst) return req;
      function has(name) { return !!inst[name] && typeof inst[name] === "function"; }
      if (has("url")) {
        var u = await inst.url(req.url, ctx);
        if (typeof u === "string" && u) req.url = u;
      }
      var bodyObj = null;
      try { bodyObj = (req.body && String(req.body).length) ? JSON.parse(req.body) : null; } catch (e) { bodyObj = null; }
      if (bodyObj && typeof bodyObj === "object" && !Array.isArray(bodyObj)) {
        var params = {};
        var hasMessages = Object.prototype.hasOwnProperty.call(bodyObj, "messages");
        var hasTools = Object.prototype.hasOwnProperty.call(bodyObj, "tools");
        var hasSystem = Object.prototype.hasOwnProperty.call(bodyObj, "system");
        var messages = bodyObj.messages;
        var tools = bodyObj.tools;
        var system = bodyObj.system;
        for (var k in bodyObj) {
          if (k === "messages" || k === "tools") continue;
          params[k] = bodyObj[k];
        }
        if (has("params")) {
          var np = await inst.params(params, ctx);
          if (np && typeof np === "object") params = np;
        }
        if (has("messages") && hasMessages) {
          var nm = await inst.messages(messages, ctx);
          if (nm !== undefined) messages = nm;
        }
        if (has("tools") && hasTools) {
          var nt = await inst.tools(tools, ctx);
          if (nt !== undefined) tools = nt;
        }
        if (has("system") && hasSystem) {
          var ns = await inst.system(system, ctx);
          if (ns !== undefined) system = ns;
        }
        var rebuilt = {};
        for (var pk in params) rebuilt[pk] = params[pk];
        if (hasMessages) rebuilt.messages = messages;
        if (hasTools) rebuilt.tools = tools;
        if (hasSystem) rebuilt.system = system;
        req.body = JSON.stringify(rebuilt);
      }
      if (has("headers")) {
        var h = await inst.headers(req.headers || {}, ctx);
        if (h && typeof h === "object") req.headers = h;
      }
      var authData = inst.auth;
      if (typeof authData === "function") {
        var a = await authData.call(inst, ctx);
        if (a && typeof a === "object") {
          if (a.headers && typeof a.headers === "object") {
            for (var hk in a.headers) req.headers[hk] = a.headers[hk];
          }
          if (a.query && typeof a.query === "object") {
            var qs = [];
            for (var qk in a.query) {
              qs.push(encodeURIComponent(qk) + "=" + encodeURIComponent(a.query[qk]));
            }
            if (qs.length) { req.url = req.url + (req.url.indexOf("?") >= 0 ? "&" : "?") + qs.join("&"); }
          }
          if (a.expiresAt !== undefined) req.authExpiresAt = a.expiresAt;
        }
      } else if (authData && typeof authData === "object" && authData.header) {
        var keyField = authData.field || "apiKey";
        if (ctx.config && ctx.config[keyField] != null) {
          req.headers[authData.header] = String(ctx.config[keyField]);
        }
      }
      return req;
    }
    function __minisPdCallApply(requestJson, ctxJson) {
      try { return __minisPdApplyInstanceMethods(requestJson, ctxJson); }
      catch (e) { return Promise.reject(e); }
    }

    // [R19.7 BOT-OFFICIAL] `async models(ctx)` returns the model list the app
    // offers for this provider. `null` means "not implemented" (the caller
    // falls back to the static `models` data).
    function __minisPdCallModels(ctxJson) {
      try {
        var inst = __minisPdBotInstance;
        if (!inst || typeof inst.models !== "function") return null;
        var ctx = __minisPdMakeCtx(JSON.parse(String(ctxJson)));
        var r = inst.models(ctx);
        return (r && typeof r.then === "function") ? r : Promise.resolve(r);
      } catch (e) { return Promise.reject(e); }
    }
    // [R19.7 BOT-OFFICIAL] `async *send(req, ctx)` may answer the request
    // itself, yielding chunks in the class's `static format`. A generator is
    // drained into an array; a plain value is a complete (non-streaming) answer.
    function __minisPdCallSend(reqJson, ctxJson) {
      try {
        var inst = __minisPdBotInstance;
        if (!inst || typeof inst.send !== "function") return null;
        var req = JSON.parse(String(reqJson));
        var ctx = __minisPdMakeCtx(JSON.parse(String(ctxJson)));
        var r = inst.send(req, ctx);
        if (r && typeof r[Symbol.asyncIterator] === "function") {
          return (async function() {
            var out = [];
            var it = r[Symbol.asyncIterator]();
            while (true) {
              var step = await it.next();
              if (step.done) {
                // `req.body.stream === false`: the recipe says to yield one
                // complete response; also accept `return {...}` for robustness.
                if (out.length === 0 && step.value !== undefined && step.value !== null) {
                  out.push(step.value);
                }
                break;
              }
              out.push(step.value);
            }
            return out;
          })();
        }
        if (r && typeof r.then === "function") {
          return r.then(function(v) { return (v === undefined ? null : v); });
        }
        return Promise.resolve(r === undefined ? null : r);
      } catch (e) { return Promise.reject(e); }
    }

    function __minisPdStartHook(value) {
      function serialize(v) {
        try {
          var s = JSON.stringify(v === undefined ? null : v);
          return typeof s === "string" ? s : "null";
        } catch (e) {
          __minisPdSettle("err", String(e));
          return null;
        }
      }
      try {
        if (value && typeof value.then === "function") {
          value.then(function(v) {
            var s = serialize(v);
            if (s !== null) { __minisPdSettle("ok", s); }
          }, function(e) {
            __minisPdSettle("err", String(e));
          });
        } else {
          var s = serialize(value);
          if (s !== null) { __minisPdSettle("ok", s); }
        }
      } catch (e) {
        __minisPdSettle("err", String(e));
      }
    }
    var console = {
      log: function(x) { __minisPdNativeLog(String(x)); },
      warn: function(x) { __minisPdNativeLog(String(x)); },
      error: function(x) { __minisPdNativeLog(String(x)); }
    };
    """#

    private static func isJSIdentStart(_ c: Character) -> Bool {
        c == "_" || c == "$" || c.isLetter
    }
    private static func isJSIdentPart(_ c: Character) -> Bool {
        isJSIdentStart(c) || c.isNumber
    }
    private static func regexCanStartAfter(_ c: Character) -> Bool {
        if c == "\0" { return true }
        return "=(:,[!&|?{};+-*%^~<>".contains(c)
    }

    /// Rewrites `while(cond)` → `while((__minisPdTick(), (cond)))` and normal
    /// `for(init;cond;update)` condition slots so every iteration checks the
    /// worker deadline from inside JS. Skips strings/comments/template literals;
    /// for-of/for-in loops are finite iterators and remain covered by the worker
    /// timeout backstop. Conservative by design: if a construct is not matched
    /// exactly, the original source is preserved.
    static func instrumentLoopConditions(_ source: String) -> String {
        let chars = Array(source)
        var out = ""
        out.reserveCapacity(chars.count + 64)
        var i = 0
        var prevSignificant: Character = "\0"
        while i < chars.count {
            let c = chars[i]
            if c == "/", i + 1 < chars.count {
                let n = chars[i + 1]
                if n == "/" {
                    let start = i
                    i += 2
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    out += String(chars[start..<i])
                    continue
                }
                if n == "*" {
                    let start = i
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(chars.count, i + 2)
                    out += String(chars[start..<i])
                    continue
                }
                if regexCanStartAfter(prevSignificant) {
                    let start = i
                    i += 1
                    var inClass = false
                    while i < chars.count {
                        let r = chars[i]
                        if r == "\\" {
                            i = min(chars.count, i + 2)
                            continue
                        }
                        if r == "[" { inClass = true }
                        else if r == "]" { inClass = false }
                        else if r == "/" && !inClass { i += 1; break }
                        else if r == "\n" { break }
                        i += 1
                    }
                    out += String(chars[start..<i])
                    prevSignificant = "/"
                    continue
                }
            }
            if c == "\"" || c == "'" {
                let start = i
                let quote = c
                i += 1
                while i < chars.count {
                    let r = chars[i]
                    i += 1
                    if r == "\\" && i < chars.count { i += 1; continue }
                    if r == quote { break }
                }
                out += String(chars[start..<i])
                prevSignificant = quote
                continue
            }
            if c == "`" {
                let start = i
                i += 1
                while i < chars.count {
                    let r = chars[i]
                    i += 1
                    if r == "\\" && i < chars.count { i += 1; continue }
                    if r == "`" { break }
                }
                out += String(chars[start..<i])
                prevSignificant = "`"
                continue
            }
            if Self.isJSIdentStart(c) {
                let start = i
                i += 1
                while i < chars.count && Self.isJSIdentPart(chars[i]) { i += 1 }
                let ident = String(chars[start..<i])
                out += ident
                prevSignificant = chars[i - 1]
                let precededByDot = out.dropLast(ident.count).last.map { $0 == "." } ?? false
                if (ident == "while" || ident == "for") && !precededByDot {
                    var j = i
                    while j < chars.count && chars[j].isWhitespace { j += 1 }
                    if j < chars.count && chars[j] == "(",
                       let close = Self.findMatchingParen(chars, open: j) {
                        let inner = String(chars[(j + 1)..<close])
                        if let rewritten = Self.rewriteLoopHeader(keyword: ident, inner: inner) {
                            out += String(chars[i..<j])
                            out += "(" + rewritten + ")"
                            i = close + 1
                            prevSignificant = ")"
                            continue
                        }
                    }
                }
                continue
            }
            out.append(c)
            i += 1
            if !c.isWhitespace { prevSignificant = c }
        }
        return out
    }

    private static func rewriteLoopHeader(keyword: String, inner: String) -> String? {
        if keyword == "while" {
            if inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            return "(__minisPdTick() && (\(inner)))"
        }
        let parts = Self.splitTopLevelSemicolons(inner)
        guard parts.count == 3 else { return nil }
        let condition = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let guarded = condition.isEmpty ? "__minisPdTick()" : "(__minisPdTick() && (\(parts[1])))"
        return "\(parts[0]); \(guarded); \(parts[2])"
    }

    private static func findMatchingParen(_ chars: [Character], open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < chars.count {
            let c = chars[i]
            if c == "\"" || c == "'" || c == "`" {
                let quote = c
                i += 1
                while i < chars.count {
                    let r = chars[i]
                    i += 1
                    if r == "\\" && i < chars.count { i += 1; continue }
                    if r == quote { break }
                }
                continue
            }
            if c == "/", i + 1 < chars.count {
                if chars[i + 1] == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if chars[i + 1] == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(chars.count, i + 2)
                    continue
                }
            }
            if c == "(" { depth += 1 }
            else if c == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func splitTopLevelSemicolons(_ text: String) -> [String] {
        let chars = Array(text)
        var parts: [String] = []
        var start = 0
        var parens = 0, brackets = 0, braces = 0
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\"" || c == "'" || c == "`" {
                let quote = c
                i += 1
                while i < chars.count {
                    let r = chars[i]
                    i += 1
                    if r == "\\" && i < chars.count { i += 1; continue }
                    if r == quote { break }
                }
                continue
            }
            if c == "/", i + 1 < chars.count {
                if chars[i + 1] == "/" {
                    i += 2
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if chars[i + 1] == "*" {
                    i += 2
                    while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(chars.count, i + 2)
                    continue
                }
            }
            if c == "(" { parens += 1 }
            else if c == ")" { parens = max(0, parens - 1) }
            else if c == "[" { brackets += 1 }
            else if c == "]" { brackets = max(0, brackets - 1) }
            else if c == "{" { braces += 1 }
            else if c == "}" { braces = max(0, braces - 1) }
            if c == ";" && parens == 0 && brackets == 0 && braces == 0 {
                parts.append(String(chars[start..<i]))
                start = i + 1
            }
            i += 1
        }
        parts.append(String(chars[start...]))
        return parts
    }
}

typealias ProviderDefinitionFetchHandler = (URLRequest, TimeInterval) throws -> (Data, URLResponse)

/// [R19.6] Runtime error localization. NSLocalizedString is used instead of the
/// app's AppLocalized helper so ProviderDefinitionRuntime.swift stays
/// compilable on its own in the standalone JavaScriptCore harness.
private func pdLocalized(_ key: String) -> String {
    NSLocalizedString(key, comment: "Provider definition")
}

private func pdLocalizedFormat(_ format: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(format, comment: "Provider definition"), arguments: args)
}
