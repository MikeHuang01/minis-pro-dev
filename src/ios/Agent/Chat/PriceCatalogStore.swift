//
//  PriceCatalogStore.swift
//  Minis - Agent/Chat
//
//  Runtime, read-only price catalog used by the session Token Usage sheet to
//  show an ESTIMATED cost. Nothing here touches billing, compaction thresholds
//  or ProviderConfigStore: it only resolves a token price for display.
//
//  Sources, highest priority first:
//    1. User custom price      — per provider + model ID (or provider "*"),
//                                any currency, saved on this device.
//    2. Live public catalog    — models.dev `api.json` (USD per 1M tokens:
//                                input / output / cache_read / cache_write).
//                                Cached as "last good" with its fetch time.
//    3. Built-in verified seed — R19 OfflinePriceCatalog (DeepSeek peak-hour
//                                USD rates, accessed 2026-12-23).
//
//  A bucket the chosen source does not publish stays nil → the cost row shows
//  "—" (unknown, never treated as free). A failed refresh never erases the
//  last-good snapshot or the seed.
//
//  Refresh is triggered (a) when the app's provider/model configuration
//  changes (ProviderConfigStore publishes config), (b) when the app becomes
//  active, (c) on opening the token / price screens, and (d) by the manual
//  "Refresh now" button in PriceSettingsSheet. Automatic refreshes are
//  throttled (24h TTL, 15min retry after a failure).
//

import Combine
import Foundation
import UIKit

// MARK: - Pure catalog core (Foundation-only)
//
// Everything between BEGIN/END PriceCatalogCore has no UIKit/SwiftUI/
// ProviderConfigStore dependency, so PriceCatalogTests.swift can extract and
// execute it as a standalone harness.

// BEGIN PriceCatalogCore

/// A price quote per ONE MILLION tokens, in `currency`. nil = not published
/// (unknown), never silently zero.
struct PriceQuote: Codable, Equatable, Sendable {
    var currency: String
    var inputPerMillion: Double?
    var cacheReadPerMillion: Double?
    var cacheWritePerMillion: Double?
    var outputPerMillion: Double?

    var hasAnyRate: Bool {
        inputPerMillion != nil || cacheReadPerMillion != nil
            || cacheWritePerMillion != nil || outputPerMillion != nil
    }

    /// Same currency and the same four rates (used to decide whether two
    /// catalog entries agree, not to compare prices for ranking).
    func sameRates(as other: PriceQuote) -> Bool {
        currency.caseInsensitiveCompare(other.currency) == .orderedSame
            && inputPerMillion == other.inputPerMillion
            && cacheReadPerMillion == other.cacheReadPerMillion
            && cacheWritePerMillion == other.cacheWritePerMillion
            && outputPerMillion == other.outputPerMillion
    }
}

/// Where a resolved quote came from.
enum PriceSourceKind: String, Codable, Equatable, Sendable {
    case custom
    case live
    case builtInSeed
}

/// A user-authored price for one provider + model ID. `provider` is matched
/// case-insensitively against the current provider instance's label, base-URL
/// host and provider type; "*" matches any provider.
struct CustomModelPrice: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var provider: String
    var modelId: String
    var quote: PriceQuote
    var updatedAt: Date
    var createdAt: Date? = nil
}

/// One priced model from the live models.dev directory.
struct LiveModelPrice: Codable, Equatable, Sendable {
    var providerId: String
    var providerName: String?
    var modelId: String
    var modelName: String?
    var quote: PriceQuote
}

/// The last successful models.dev fetch, kept on disk as last-good.
struct LivePriceSnapshot: Codable, Equatable, Sendable {
    var fetchedAt: Date
    var sourceURL: String
    var entries: [LiveModelPrice]
}

/// A resolved price plus everything the UI needs to say where it came from.
struct ResolvedPriceQuote: Equatable, Sendable {
    var quote: PriceQuote
    var source: PriceSourceKind
    var updatedAt: Date?
    /// Human-readable provider the quote belongs to (models.dev provider
    /// display name, or the user's provider field). nil for the seed / "*".
    var providerLabel: String?
    /// Human-readable model the quote belongs to (catalog name or model ID).
    var modelLabel: String?
    /// Version / origin detail: the built-in seed's published version tag,
    /// "models.dev" for live entries, the custom entry id for custom prices.
    var detail: String?
    var customId: String? = nil
}

enum PriceCatalogKeys {
    /// Trim + lowercase. Used for provider and model ID comparison.
    static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Lowercase, alphanumerics only: "GitHub Copilot" and "github-copilot"
    /// fold to the same key. Used only for provider-name matching.
    static func fold(_ s: String) -> String {
        var out = ""
        for u in s.lowercased().unicodeScalars where CharacterSet.alphanumerics.contains(u) {
            out.unicodeScalars.append(u)
        }
        return out
    }
}

/// Maps an app provider instance (label / base URL host / provider type) to
/// the candidate models.dev provider keys, most specific first.
enum PriceProviderMatcher {
    static func candidates(label: String?, host: String?,
                           providerTypeRaw: String?, providerTypeDisplayName: String?) -> [String] {
        var out: [String] = []
        func add(_ s: String?) {
            guard let s else { return }
            let n = PriceCatalogKeys.normalize(s)
            if !n.isEmpty && !out.contains(n) { out.append(n) }
        }

        // 1. The instance label the user sees (e.g. "DeepSeek").
        if let label {
            let n = PriceCatalogKeys.normalize(label)
            add(n)
            add(n.replacingOccurrences(of: " ", with: "-"))
            add(PriceCatalogKeys.fold(label))
        }

        // 2. A custom base URL's host (e.g. api.deepseek.com → deepseek).
        if let host {
            let h = PriceCatalogKeys.normalize(host)
            add(h)
            add(h.replacingOccurrences(of: ".", with: "-"))
            let labels = h.split(separator: ".").map(String.init)
            let tlds: Set<String> = ["com", "ai", "cn", "io", "net", "org", "dev", "app", "co", "cloud", "tech", "xyz", "info"]
            var core = labels.filter { !tlds.contains($0) }
            if let first = core.first, ["api", "www", "chat", "generativelanguage"].contains(first) {
                core.removeFirst()
            }
            if let name = core.last {
                add(name)
                switch name {
                case "googleapis": add("google")
                case "githubcopilot", "github": add("github-copilot")
                case "x": add("xai")
                case "moonshot": add("moonshotai")
                default: break
                }
            }
        }

        // 3. The app provider type. Last resort: `.openAI` hosts many
        //    OpenAI-compatible vendors, so a label/host match above wins.
        if let raw = providerTypeRaw {
            switch raw {
            case "openAI", "openAIResponses": add("openai")
            case "anthropic": add("anthropic")
            case "gemini", "antigravity": add("google")
            case "xAI": add("xai")
            case "openRouter": add("openrouter")
            case "kimiCode": add("kimi-code-plan-global"); add("moonshotai")
            case "githubCopilot": add("github-copilot")
            default: break
            }
        }
        if let display = providerTypeDisplayName {
            add(PriceCatalogKeys.fold(display))
        }
        return out
    }
}

/// Parses models.dev `api.json` into priced entries. Lenient: a malformed
/// provider/model is skipped, never failing the whole catalog. Missing cost
/// keys stay nil. Prices are USD per 1M tokens on models.dev.
enum ModelsDevPriceParser {
    static let currency = "USD"

    static func parse(_ data: Data, fetchedAt: Date, sourceURL: String) -> LivePriceSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data),
              let providers = root as? [String: Any] else { return nil }
        func number(_ value: Any?) -> Double? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            return d.isFinite && d >= 0 ? d : nil
        }
        var entries: [LiveModelPrice] = []
        entries.reserveCapacity(4096)
        for (providerKey, rawProvider) in providers {
            guard let provider = rawProvider as? [String: Any],
                  let models = provider["models"] as? [String: Any] else { continue }
            let providerId = PriceCatalogKeys.normalize(providerKey)
            let providerName = provider["name"] as? String
            for (modelKey, rawModel) in models {
                guard let model = rawModel as? [String: Any],
                      let cost = model["cost"] as? [String: Any] else { continue }
                let quote = PriceQuote(
                    currency: currency,
                    inputPerMillion: number(cost["input"]),
                    cacheReadPerMillion: number(cost["cache_read"]),
                    cacheWritePerMillion: number(cost["cache_write"]),
                    outputPerMillion: number(cost["output"]))
                // A cost object with none of the four token rates is not a
                // usable price (e.g. only image/audio rates) → skipped.
                guard quote.hasAnyRate else { continue }
                let id = (model["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? modelKey
                entries.append(LiveModelPrice(
                    providerId: providerId,
                    providerName: providerName,
                    modelId: id,
                    modelName: model["name"] as? String,
                    quote: quote))
            }
        }
        guard !entries.isEmpty else { return nil }
        return LivePriceSnapshot(fetchedAt: fetchedAt, sourceURL: sourceURL, entries: entries)
    }
}

enum PriceRateField: String, Equatable {
    case input, cacheRead, cacheWrite, output
}

enum PriceInputError: Error, Equatable {
    case providerRequired
    case modelRequired
    case currencyInvalid
    case noRates
    case invalidRate(field: PriceRateField)
}

/// Validation + construction for the custom-price editor. Pure so the editor
/// and the standalone harness agree on what is accepted.
enum CustomPriceDraft {
    /// "" / whitespace → nil (unknown); non-negative finite decimal → value;
    /// anything else → invalid.
    static func parseRate(_ text: String) -> (value: Double?, valid: Bool) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return (nil, true) }
        guard let d = Double(t), d.isFinite, d >= 0 else { return (nil, false) }
        return (d, true)
    }

    static func make(id: String?, provider: String, modelId: String, currency: String,
                     input: String, cacheRead: String, cacheWrite: String, output: String,
                     now: Date = Date(), createdAt: Date? = nil) -> Result<CustomModelPrice, PriceInputError> {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return .failure(.providerRequired) }
        let m = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty else { return .failure(.modelRequired) }
        let c = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !c.isEmpty, c.count <= 8,
              c.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) else {
            return .failure(.currencyInvalid)
        }
        var values: [Double?] = []
        let fields: [(PriceRateField, String)] = [
            (.input, input), (.cacheRead, cacheRead), (.cacheWrite, cacheWrite), (.output, output)
        ]
        for (field, text) in fields {
            let parsed = parseRate(text)
            guard parsed.valid else { return .failure(.invalidRate(field: field)) }
            values.append(parsed.value)
        }
        guard values.contains(where: { $0 != nil }) else { return .failure(.noRates) }
        let quote = PriceQuote(currency: c, inputPerMillion: values[0], cacheReadPerMillion: values[1],
                               cacheWritePerMillion: values[2], outputPerMillion: values[3])
        return .success(CustomModelPrice(
            id: id ?? UUID().uuidString, provider: p, modelId: m, quote: quote,
            updatedAt: now, createdAt: createdAt ?? now))
    }
}

/// Source priority: custom > live public catalog > built-in verified seed.
enum PriceCatalogResolver {
    /// User custom price. Order: provider hint + model ID → wildcard "*" +
    /// model ID → a unique custom entry for this model ID (or several that
    /// all quote the same rates). Never invents a price for another model ID.
    static func customMatch(modelId: String, providerHints: [String],
                            customs: [CustomModelPrice]) -> CustomModelPrice? {
        let model = PriceCatalogKeys.normalize(modelId)
        let hints = Set(providerHints.map(PriceCatalogKeys.normalize).filter { !$0.isEmpty })
        let ordered = customs.sorted { $0.updatedAt > $1.updatedAt }
        if let exact = ordered.first(where: {
            hints.contains(PriceCatalogKeys.normalize($0.provider))
                && PriceCatalogKeys.normalize($0.modelId) == model
        }) { return exact }
        if let wildcard = ordered.first(where: {
            PriceCatalogKeys.normalize($0.provider) == "*"
                && PriceCatalogKeys.normalize($0.modelId) == model
        }) { return wildcard }
        let modelOnly = ordered.filter { PriceCatalogKeys.normalize($0.modelId) == model }
        guard let first = modelOnly.first else { return nil }
        // Only unambiguous when the models are the same model: either a
        // single custom entry, or every matching entry quotes the same rates.
        if modelOnly.allSatisfy({ $0.quote.sameRates(as: first.quote) }) { return first }
        return nil
    }

    /// Live models.dev price. Tries the provider hints in order; if none has
    /// the model, accepts a model-ID-only match ONLY when every catalog entry
    /// for that model ID agrees on the rates (otherwise provider context is
    /// missing and picking one would be a guess).
    static func liveMatch(modelId: String, providerHints: [String],
                          snapshot: LivePriceSnapshot?) -> LiveModelPrice? {
        guard let snapshot else { return nil }
        let model = PriceCatalogKeys.normalize(modelId)
        guard !model.isEmpty else { return nil }
        let modelTail = model.split(separator: "/").last.map(String.init) ?? model
        func modelMatches(_ e: LiveModelPrice) -> Bool {
            let mid = PriceCatalogKeys.normalize(e.modelId)
            if mid == model { return true }
            // A catalog entry may carry a routing prefix ("vendor/model").
            if !model.contains("/"), let tail = mid.split(separator: "/").last.map(String.init), tail == model {
                return true
            }
            return false
        }
        let hints = providerHints.map(PriceCatalogKeys.normalize).filter { !$0.isEmpty }
        for h in hints {
            // Prefer an exact normalized provider key, then a folded one.
            if let e = snapshot.entries.first(where: { PriceCatalogKeys.normalize($0.providerId) == h && modelMatches($0) }) {
                return e
            }
            let folded = PriceCatalogKeys.fold(h)
            if let e = snapshot.entries.first(where: { PriceCatalogKeys.fold($0.providerId) == folded && modelMatches($0) }) {
                return e
            }
        }
        // A hint containing a routing prefix ("openai/gpt-4o"): try the tail.
        if modelTail != model, hints.contains(where: { $0 == modelTail }) {
            if let e = snapshot.entries.first(where: { PriceCatalogKeys.normalize($0.providerId) == modelTail && PriceCatalogKeys.normalize($0.modelId) == modelTail }) {
                return e
            }
        }
        let matches = snapshot.entries.filter(modelMatches)
        guard let first = matches.first else { return nil }
        if matches.allSatisfy({ $0.quote.sameRates(as: first.quote) }) { return first }
        return nil
    }

    static func resolve(modelId: String?, providerHints: [String],
                        live: LivePriceSnapshot?, customs: [CustomModelPrice],
                        seed: ResolvedPriceQuote?) -> ResolvedPriceQuote? {
        guard let raw = modelId else { return seed }
        let model = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return seed }
        if let c = customMatch(modelId: model, providerHints: providerHints, customs: customs) {
            return ResolvedPriceQuote(
                quote: c.quote, source: .custom, updatedAt: c.updatedAt,
                providerLabel: c.provider == "*" ? nil : c.provider,
                modelLabel: c.modelId, detail: c.id, customId: c.id)
        }
        if let l = liveMatch(modelId: model, providerHints: providerHints, snapshot: live) {
            return ResolvedPriceQuote(
                quote: l.quote, source: .live, updatedAt: live?.fetchedAt,
                providerLabel: l.providerName ?? l.providerId,
                modelLabel: l.modelName ?? l.modelId,
                detail: live?.sourceURL ?? "models.dev", customId: nil)
        }
        return seed
    }
}

// END PriceCatalogCore

// MARK: - Store

@MainActor
final class PriceCatalogStore: ObservableObject {
    static let shared = PriceCatalogStore()

    /// How long a successful live snapshot is considered fresh for automatic
    /// refreshes. Manual refresh always fetches.
    static let refreshTTL: TimeInterval = 24 * 60 * 60
    /// After a failed automatic fetch, wait this long before trying again.
    static let failureRetryInterval: TimeInterval = 15 * 60

    static let defaultSourceURL = URL(string: "https://models.dev/api.json")!
    static let customDefaultsKey = "priceCatalog.custom.v1"

    /// User custom prices, newest first.
    @Published private(set) var customPrices: [CustomModelPrice] = []
    /// Last successful models.dev snapshot (in memory + persisted last-good).
    @Published private(set) var liveSnapshot: LivePriceSnapshot?
    @Published private(set) var isRefreshing = false
    /// Last automatic/manual refresh attempt (successful or not).
    @Published private(set) var lastAttemptAt: Date?
    /// Non-nil after the most recent refresh failed; the previous snapshot (if
    /// any) and the built-in seed are still used.
    @Published private(set) var lastError: String?

    let sourceURL: URL

    private let defaults: UserDefaults
    private let snapshotFileURL: URL
    private let session: URLSession?
    private var foregroundObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    init(defaults: UserDefaults = .standard,
         snapshotFileURL: URL? = nil,
         session: URLSession? = nil,
         sourceURL: URL = PriceCatalogStore.defaultSourceURL,
         observeSystem: Bool = true,
         observeProviderConfig: Bool = true) {
        self.defaults = defaults
        self.snapshotFileURL = snapshotFileURL ?? Self.defaultSnapshotURL()
        self.session = session
        self.sourceURL = sourceURL
        loadCustomPrices()
        loadLiveSnapshot()
        if observeSystem {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                // [R19.5 E1] Automatic price-catalog refresh is optional
                // background work; the manual "Refresh now"/settings appear
                // path (`refreshOnAppear`) stays direct for the waiting user.
                Task { @MainActor in
                    _ = try? await LaunchTaskBudget.shared.run(.background) {
                        await self?.refreshIfNeeded()
                    }
                }
            }
            if observeProviderConfig {
                // "Follow the app's model catalog refresh": ProviderConfigStore
                // publishes a new config after refreshAllModelsIfNeeded /
                // refreshModels / any config save. Debounced; refreshIfNeeded's
                // TTL keeps this to at most one fetch per TTL.
                ProviderConfigStore.shared.objectWillChange
                    .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
                    .sink { [weak self] _ in
                        Task { @MainActor in
                            _ = try? await LaunchTaskBudget.shared.run(.background) {
                                await self?.refreshIfNeeded()
                            }
                        }
                    }
                    .store(in: &cancellables)
            }
        }
    }

    // MARK: Resolution

    /// Provider keys a `ProviderInstance` can be priced under, most specific
    /// first (instance label → base-URL host → provider type).
    func providerHints(for instance: ProviderInstance?) -> [String] {
        guard let instance else { return [] }
        let host = instance.customBaseURL.flatMap { URL(string: $0)?.host }
        return PriceProviderMatcher.candidates(
            label: instance.label, host: host,
            providerTypeRaw: instance.providerType.rawValue,
            providerTypeDisplayName: instance.providerType.displayName)
    }

    /// The built-in R19 verified seed (DeepSeek peak-hour USD rates).
    func seedPrice(for modelId: String?) -> ResolvedPriceQuote? {
        guard let id = modelId, let p = OfflinePriceCatalog.prices(for: id) else { return nil }
        let quote = PriceQuote(
            currency: p.currency,
            inputPerMillion: p.inputPerMillion,
            cacheReadPerMillion: p.cacheReadPerMillion,
            cacheWritePerMillion: p.cacheWritePerMillion,
            outputPerMillion: p.outputPerMillion)
        return ResolvedPriceQuote(
            quote: quote, source: .builtInSeed, updatedAt: nil,
            providerLabel: nil, modelLabel: id, detail: p.version, customId: nil)
    }

    /// Resolve the price for one model under one provider instance:
    /// custom > live models.dev > built-in seed; nil = unknown ("—").
    func resolvePrice(modelId: String?, instance: ProviderInstance?) -> ResolvedPriceQuote? {
        PriceCatalogResolver.resolve(
            modelId: modelId,
            providerHints: providerHints(for: instance),
            live: liveSnapshot,
            customs: customPrices,
            seed: seedPrice(for: modelId))
    }

    // MARK: Custom prices

    @discardableResult
    func saveCustomPrice(id: String?, provider: String, modelId: String, currency: String,
                         input: String, cacheRead: String, cacheWrite: String, output: String,
                         now: Date = Date()) -> Result<CustomModelPrice, PriceInputError> {
        let existing = id.flatMap { editId in customPrices.first { $0.id == editId } }
        let result = CustomPriceDraft.make(
            id: existing?.id ?? id, provider: provider, modelId: modelId, currency: currency,
            input: input, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output,
            now: now, createdAt: existing?.createdAt ?? now)
        guard case .success(let saved) = result else { return result }
        if let idx = customPrices.firstIndex(where: { $0.id == saved.id }) {
            customPrices[idx] = saved
        } else {
            customPrices.insert(saved, at: 0)
        }
        persistCustomPrices()
        return .success(saved)
    }

    func deleteCustomPrice(id: String) {
        let before = customPrices.count
        customPrices.removeAll { $0.id == id }
        if customPrices.count != before { persistCustomPrices() }
    }

    private func loadCustomPrices() {
        guard let data = defaults.data(forKey: Self.customDefaultsKey),
              let decoded = try? JSONDecoder().decode([CustomModelPrice].self, from: data) else {
            customPrices = []
            return
        }
        customPrices = decoded.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func persistCustomPrices() {
        guard let data = try? JSONEncoder().encode(customPrices) else { return }
        defaults.set(data, forKey: Self.customDefaultsKey)
    }

    // MARK: Live snapshot persistence

    private static func defaultSnapshotURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("PriceCatalog", isDirectory: true)
            .appendingPathComponent("live-prices.json")
    }

    private func loadLiveSnapshot() {
        guard let data = try? Data(contentsOf: snapshotFileURL),
              let decoded = try? JSONDecoder().decode(LivePriceSnapshot.self, from: data),
              !decoded.entries.isEmpty else { return }
        liveSnapshot = decoded
    }

    private func persistLiveSnapshot(_ snapshot: LivePriceSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        let dir = snapshotFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: snapshotFileURL, options: .atomic)
    }

    // MARK: Refresh

    /// Fetch and replace the last-good snapshot. On any failure the previous
    /// snapshot and the seed stay in place and `lastError` is set.
    func refresh(now: Date = Date()) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        lastAttemptAt = now
        defer { isRefreshing = false }
        do {
            let snapshot = try await Self.fetchSnapshot(
                from: sourceURL, now: now, session: session ?? NetworkSessionFactory.plain())
            liveSnapshot = snapshot
            lastError = nil
            persistLiveSnapshot(snapshot)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Automatic trigger: fetch only when there is no snapshot, it is older
    /// than `refreshTTL`, and (after a failure) the retry interval has passed.
    func refreshIfNeeded(now: Date = Date()) async {
        guard !isRefreshing else { return }
        if let snap = liveSnapshot, now.timeIntervalSince(snap.fetchedAt) < Self.refreshTTL, now.timeIntervalSince(snap.fetchedAt) >= 0 {
            return
        }
        if let attempt = lastAttemptAt, lastError != nil, now.timeIntervalSince(attempt) >= 0,
           now.timeIntervalSince(attempt) < Self.failureRetryInterval {
            return
        }
        await refresh(now: now)
    }

    /// Nonisolated so network I/O + JSON parsing run off the main actor.
    private nonisolated static func fetchSnapshot(from url: URL, now: Date,
                                                  session: URLSession) async throws -> LivePriceSnapshot {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // [R19.5 E3] Price-catalog refresh is a network-heavy exchange; the
        // lease covers only the HTTP call (timeout/retry semantics unchanged).
        let (data, response) = try await HeavyResourceScheduler.shared.withLease(.network) {
            try await session.compat14Data(for: request)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PriceCatalogFetchError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard let snapshot = ModelsDevPriceParser.parse(data, fetchedAt: now, sourceURL: url.absoluteString) else {
            throw PriceCatalogFetchError.unreadableCatalog
        }
        return snapshot
    }

    /// Called by views when they appear, so the first foreground after a day
    /// picks up new published prices even if no provider config changed.
    func refreshOnAppear() async {
        await refreshIfNeeded()
    }
}

enum PriceCatalogFetchError: LocalizedError {
    case http(Int)
    case unreadableCatalog

    var errorDescription: String? {
        switch self {
        case .http(let code): return "models.dev HTTP \(code)"
        case .unreadableCatalog: return "models.dev returned no readable prices"
        }
    }
}

// MARK: - Bridging to the R19 cost snapshot

extension ResolvedPriceQuote {
    /// The R19 cost formula is unchanged (`UsageCostSnapshot.cost(prices:)`);
    /// only the rate source is now dynamic. Every bucket rate is passed
    /// through as-is (nil stays nil); the search per-request price is not part
    /// of models.dev / custom token prices and stays nil = unknown.
    func usagePrices() -> UsageCostSnapshot.Prices {
        let version: String
        switch source {
        case .custom:
            version = "custom-price-\(customId ?? "user")"
        case .live:
            version = "models-dev-\(Int((updatedAt ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970))"
        case .builtInSeed:
            version = detail ?? OfflinePriceCatalog.version
        }
        return UsageCostSnapshot.Prices(
            currency: quote.currency, version: version,
            inputPerMillion: quote.inputPerMillion,
            cacheReadPerMillion: quote.cacheReadPerMillion,
            cacheWritePerMillion: quote.cacheWritePerMillion,
            outputPerMillion: quote.outputPerMillion,
            independentSearchPerRequest: nil)
    }
}
