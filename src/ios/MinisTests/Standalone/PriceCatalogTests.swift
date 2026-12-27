// Executable harness for PriceCatalogStore (runtime token price catalog).
//
// Extracts the shipping Foundation-only `// BEGIN PriceCatalogCore … // END
// PriceCatalogCore` block from Agent/Chat/PriceCatalogStore.swift and runs it:
//   • models.dev parser: cost fields, missing → nil, zero preserved, malformed
//     entries skipped, real bundled models-dev-api.json parsed;
//   • provider matching: label / base-URL host / provider type → models.dev keys;
//   • custom price validation: required fields, currency, non-negative rates,
//     at least one rate, empty stays nil, "0" is a published free rate;
//   • resolution priority: custom > live > built-in seed, provider-scoped
//     custom/wildcard/unique fallback, live hint order, folded provider name,
//     unambiguous-only model-ID match, unknown stays nil.
// Plus source contracts for refresh/foreground/config triggers, last-good
// persistence, the R19 cost snapshot bridge and the sheet wiring/localization.
// No network: refresh itself is wired in source, not executed here.
//
// Run: cd src/ios/MinisTests/Standalone && swift PriceCatalogTests.swift
// (or `swift src/ios/MinisTests/Standalone/PriceCatalogTests.swift`).

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let standaloneDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iosRoot = standaloneDir.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let storeSource = source("Agent/Chat/PriceCatalogStore.swift")
let usageSheet = source("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")
let priceSheet = source("Views/Chat/AIChatView/Sheets/PriceSettingsSheet.swift")
let usageView = source("Views/Chat/UsageStatsView.swift")
let contextSource = source("Agent/Chat/ContextPolicy.swift")

check("PriceCatalogStore.swift readable", !storeSource.isEmpty)
check("TokenUsageSheet.swift readable", !usageSheet.isEmpty)
check("PriceSettingsSheet.swift readable", !priceSheet.isEmpty)
check("UsageStatsView.swift readable", !usageView.isEmpty)

print("\n[1] Core is pure Foundation-only")
guard let begin = storeSource.range(of: "// BEGIN PriceCatalogCore"),
      let end = storeSource.range(of: "// END PriceCatalogCore", range: begin.upperBound..<storeSource.endIndex) else {
    print("  ❌ could not locate BEGIN/END PriceCatalogCore markers")
    exit(1)
}
let pureBlock = String(storeSource[begin.upperBound..<end.lowerBound])
check("core does not touch UIKit / Combine / ProviderConfigStore / OfflinePriceCatalog",
      !pureBlock.contains("UIKit") && !pureBlock.contains("Combine")
      && !pureBlock.contains("ProviderConfigStore") && !pureBlock.contains("OfflinePriceCatalog"))

print("\n[2] Store wiring: seed, persistence, triggers, no erasing on failure")
check("built-in seed reuses the R19 verified OfflinePriceCatalog (DeepSeek peak USD)",
      storeSource.contains("OfflinePriceCatalog.prices(for: id)")
      && contextSource.contains("offline-public-prices-2026-12-23-peak-upper-bound"))
check("resolution priority is custom → live → seed",
      storeSource.contains("PriceCatalogResolver.resolve(")
      && storeSource.contains("providerHints: providerHints(for: instance),")
      && storeSource.contains("live: liveSnapshot,")
      && storeSource.contains("customs: customPrices,")
      && storeSource.contains("seed: seedPrice(for: modelId))"))
check("models.dev is the live public source and only priced entries are kept",
      storeSource.contains("https://models.dev/api.json")
      && storeSource.contains("ModelsDevPriceParser.parse(data, fetchedAt: now, sourceURL: url.absoluteString)")
      && pureBlock.contains("cost_read") == false
      && pureBlock.contains("cache_read") && pureBlock.contains("cache_write"))
check("live snapshot is persisted as last-good with fetch time and reloaded on init",
      storeSource.contains("struct LivePriceSnapshot: Codable")
      && storeSource.contains("persistLiveSnapshot(snapshot)")
      && storeSource.contains("loadLiveSnapshot()")
      && storeSource.contains("live-prices.json")
      && storeSource.contains("fetchedAt: now"))
check("a failed refresh keeps the last snapshot and seed (only lastError changes)",
      storeSource.contains("lastError = error.localizedDescription")
      && !storeSource.contains("liveSnapshot = nil")
      && storeSource.contains("refreshIfNeeded"))
check("automatic refresh is throttled (24h TTL, 15min retry) and manual refresh always fetches",
      storeSource.contains("static let refreshTTL: TimeInterval = 24 * 60 * 60")
      && storeSource.contains("static let failureRetryInterval: TimeInterval = 15 * 60")
      && storeSource.contains("func refresh(now: Date = Date()) async")
      && storeSource.contains("func refreshIfNeeded(now: Date = Date()) async"))
check("triggers: app foreground + ProviderConfigStore config/model catalogue changes",
      storeSource.contains("UIApplication.didBecomeActiveNotification")
      && storeSource.contains("ProviderConfigStore.shared.objectWillChange")
      && storeSource.contains("refreshOnAppear()"))
check("custom prices persist per device; CRUD supports save/update/delete",
      storeSource.contains("static let customDefaultsKey = \"priceCatalog.custom.v1\"")
      && storeSource.contains("func saveCustomPrice(")
      && storeSource.contains("func deleteCustomPrice(id: String)")
      && storeSource.contains("persistCustomPrices()"))
check("R19 cost bridge keeps the unchanged UsageCostSnapshot.Prices shape, search rate stays nil",
      storeSource.contains("func usagePrices() -> UsageCostSnapshot.Prices")
      && storeSource.contains("independentSearchPerRequest: nil")
      && storeSource.contains("currency: quote.currency, version: version"))

print("\n[3] Sheet wiring + localization")
check("token sheet resolves the price through the store (custom > live > seed)",
      usageSheet.contains("priceStore.resolvePrice(modelId: sessionModelId, instance: currentInstance)")
      && usageSheet.contains("let prices: UsageCostSnapshot.Prices? = resolvedPrice?.usagePrices()"))
check("missing calibration ids alone do not imply a cross-model session; conflicting known ids remain unsafe",
      usageSheet.contains("sessionHasNoConflictingModelAttribution = attributedModelIds.count <= 1")
      && usageSheet.contains("attributedModelIds.first == nil || attributedModelIds.first == currentModelId")
      && usageSheet.contains("sessionHasNoConflictingModelAttribution\n                    && allUsageMessagesHaveModelId"))
check("provider-specific price is suppressed when session rows lack provider attribution",
      usageSheet.contains("Model attribution is incomplete for a provider-specific price; cost is unknown, not zero.")
      && usageSheet.contains("&& currentInstance != nil && !ambiguousProvider")
      && usageSheet.contains("$0.providerInstanceId != active.providerInstanceId"))
check("visible assistant output without usage makes session totals partial and cost unknown",
      usageSheet.contains("Only reported usage is included; visible assistant output without usage is unknown, not zero.")
      && usageSheet.contains("hasVisibleAssistantOutputWithoutUsage\n                        ? nil : cost.cost(prices: prices)"))
check("R18 N2 policy contract strings are preserved in TokenUsageSheet",
      usageSheet.contains("UsageCostSnapshot(basis: .reportedSession, input: s.input,")
      && usageSheet.contains("let inputTotal = cost.totalInput")
      && usageSheet.contains("cost.cost(prices: prices)")
      && usageSheet.contains("?? \"—\""))
check("price settings entry lives in the session token sheet",
      usageSheet.contains("PriceSettingsSheet(") && usageSheet.contains("LKey(\"Price settings\")"))
check("token sheet has no hard-coded English Text/label literals left",
      !usageSheet.contains("Text(\"") && !usageSheet.contains("StatRow(label: \"")
      && !usageSheet.contains("Section(header: Text(\"") && !usageSheet.contains("Button(\""))
check("all three usage views localize through AppLocalized / LKey",
      usageView.contains("LKey(") && usageView.contains("AppLocalized(")
      && !usageView.contains("Text(\"") && !usageView.contains("Picker(\"") && !usageView.contains("Button(\"")
      && priceSheet.contains("LKey(") && priceSheet.contains("AppLocalized(")
      && !priceSheet.contains("Text(\"") && !priceSheet.contains("Button(\"") && !priceSheet.contains("TextField(\""))
check("price rows show source + timestamp + per-1M-token units and unknown as —",
      usageSheet.contains("PriceCatalogFormat.sourceLabel(resolved)")
      && usageSheet.contains("PriceCatalogFormat.quoteLine(resolved.quote)")
      && usageSheet.contains("PriceCatalogFormat.amount($0)")
      && priceSheet.contains("PriceCatalogFormat.timestamp(")
      && priceSheet.contains("LKey(\"Price source\")")
      && priceSheet.contains("LKey(\"This session\")"))

let childSource = ##"""
import Foundation

var checks = 0
var failed = 0
func expect(_ ok: Bool, _ label: String) {
    if ok { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
func failureOf<T>(_ r: Result<T, PriceInputError>) -> PriceInputError? {
    if case .failure(let e) = r { return e }
    return nil
}

// ---------- 1. models.dev parser ----------
let sample = #"""
{
  "deepseek": {"id":"deepseek","name":"DeepSeek","models":{
    "deepseek-flash":{"id":"deepseek-flash","name":"DeepSeek Flash","cost":{"input":0.15,"output":0.6,"cache_read":0.003}},
    "free-model":{"id":"free-model","cost":{"input":0,"output":0}},
    "no-cost":{"id":"no-cost"}
  }},
  "anthropic": {"name":"Anthropic","models":{
    "claude-x":{"id":"claude-x","name":"Claude X","cost":{"input":3,"output":15,"cache_read":0.3,"cache_write":3.75}}
  }},
  "bad": {"models":{"weird":{"cost":{"input":"oops","output":true}}}},
  "broken": 42
}
"""#
let fetched = Date(timeIntervalSince1970: 5000)
let snap = ModelsDevPriceParser.parse(Data(sample.utf8), fetchedAt: fetched, sourceURL: "https://models.dev/api.json")
expect(snap != nil, "sample parses")
expect(snap?.entries.count == 3, "only entries with at least one numeric token rate (got \(snap?.entries.count ?? -1))")
expect(snap?.fetchedAt == fetched && snap?.sourceURL == "https://models.dev/api.json", "snapshot keeps fetch time + source")
if let e = snap?.entries.first(where: { $0.providerId == "deepseek" && $0.modelId == "deepseek-flash" }) {
    expect(e.providerName == "DeepSeek" && e.modelName == "DeepSeek Flash", "display names kept")
    expect(e.quote.currency == "USD", "models.dev prices are USD")
    expect(e.quote.inputPerMillion == 0.15 && e.quote.outputPerMillion == 0.6, "input/output parsed")
    expect(e.quote.cacheReadPerMillion == 0.003, "cache_read parsed")
    expect(e.quote.cacheWritePerMillion == nil, "missing cache_write stays nil (unknown), not 0")
} else { expect(false, "deepseek-flash entry present") }
if let f = snap?.entries.first(where: { $0.modelId == "free-model" }) {
    expect(f.quote.inputPerMillion == 0 && f.quote.outputPerMillion == 0, "published zero stays 0 (free), not unknown")
} else { expect(false, "free-model entry present") }
if let c = snap?.entries.first(where: { $0.providerId == "anthropic" && $0.modelId == "claude-x" }) {
    expect(c.quote.cacheWritePerMillion == 3.75, "cache_write parsed")
    expect(c.quote.inputPerMillion == 3 && c.quote.outputPerMillion == 15, "anthropic rates parsed")
} else { expect(false, "claude-x entry present") }
expect(ModelsDevPriceParser.parse(Data("not json".utf8), fetchedAt: fetched, sourceURL: "x") == nil, "garbage → nil")
expect(ModelsDevPriceParser.parse(Data("{}".utf8), fetchedAt: fetched, sourceURL: "x") == nil, "no priced entries → nil")

let args = CommandLine.arguments
if args.count > 1, let d = FileManager.default.contents(atPath: args[1]),
   let real = ModelsDevPriceParser.parse(d, fetchedAt: fetched, sourceURL: "https://models.dev/api.json") {
    expect(real.entries.count > 1000, "bundled models-dev-api.json yields >1000 priced entries (got \(real.entries.count))")
    let ds = real.entries.first { $0.providerId == "deepseek" && $0.modelId == "deepseek-flash" }
    expect(ds?.quote.inputPerMillion != nil && ds?.quote.outputPerMillion != nil && ds?.quote.cacheReadPerMillion != nil,
           "bundled deepseek-flash has input/output/cache_read")
    expect(ds?.quote.cacheWritePerMillion == nil, "bundled deepseek-flash cache_write is missing → nil")
    let claude = real.entries.first { $0.providerId == "anthropic" && $0.modelId == "claude-sonnet-4-5" }
    expect(claude?.quote.cacheWritePerMillion == 3.75, "bundled anthropic claude-sonnet-4-5 cache_write parsed")
} else {
    expect(false, "bundled models-dev-api.json parse (arg \(args.count > 1 ? args[1] : "missing"))")
}

// ---------- 2. provider matching ----------
let deepSeekHints = PriceProviderMatcher.candidates(label: "DeepSeek", host: nil, providerTypeRaw: "openAI", providerTypeDisplayName: "OpenAI")
expect(deepSeekHints.first == "deepseek", "label DeepSeek wins over the generic OpenAI-compatible type (got \(deepSeekHints))")
expect(deepSeekHints.contains("openai"), "type openAI remains a later candidate")
let hostHints = PriceProviderMatcher.candidates(label: "Work", host: "api.deepseek.com", providerTypeRaw: "openAI", providerTypeDisplayName: "OpenAI")
expect(hostHints.contains("deepseek"), "base-URL host api.deepseek.com → deepseek")
if let di = hostHints.firstIndex(of: "deepseek"), let oi = hostHints.firstIndex(of: "openai") {
    expect(di < oi, "host match precedes generic type fallback")
} else { expect(false, "host hints include deepseek and openai") }
let copilotHints = PriceProviderMatcher.candidates(label: "GitHub Copilot", host: nil, providerTypeRaw: "githubCopilot", providerTypeDisplayName: "GitHub Copilot")
expect(copilotHints.contains { PriceCatalogKeys.fold($0) == PriceCatalogKeys.fold("github-copilot") }, "GitHub Copilot folds to github-copilot")
expect(PriceProviderMatcher.candidates(label: nil, host: nil, providerTypeRaw: "gemini", providerTypeDisplayName: "Google Gemini").contains("google"), "gemini → google")
expect(PriceProviderMatcher.candidates(label: nil, host: nil, providerTypeRaw: "antigravity", providerTypeDisplayName: "Antigravity").contains("google"), "antigravity → google")
expect(PriceProviderMatcher.candidates(label: nil, host: nil, providerTypeRaw: "xAI", providerTypeDisplayName: "xAI (Grok)").contains("xai"), "xAI → xai")
expect(PriceProviderMatcher.candidates(label: nil, host: nil, providerTypeRaw: "openRouter", providerTypeDisplayName: "OpenRouter").contains("openrouter"), "openRouter → openrouter")
expect(PriceProviderMatcher.candidates(label: "Kimi Code", host: nil, providerTypeRaw: "kimiCode", providerTypeDisplayName: "Kimi Code").contains("kimi-code-plan-global"), "kimiCode → kimi-code-plan-global")
expect(PriceProviderMatcher.candidates(label: "Anthropic", host: nil, providerTypeRaw: "anthropic", providerTypeDisplayName: "Anthropic").first == "anthropic", "Anthropic label first")
expect(PriceProviderMatcher.candidates(label: nil, host: nil, providerTypeRaw: "unsupported", providerTypeDisplayName: nil).isEmpty, "unknown/unsupported type with no label yields no candidates")

// ---------- 3. custom price validation ----------
switch CustomPriceDraft.make(id: nil, provider: "DeepSeek", modelId: "deepseek-v4-flash", currency: "usd",
                             input: "0.30", cacheRead: "0.006", cacheWrite: "", output: "1.20") {
case .success(let p):
    expect(p.quote.currency == "USD", "currency is trimmed + uppercased")
    expect(p.quote.inputPerMillion == 0.30 && p.quote.cacheReadPerMillion == 0.006, "input/cache read parsed")
    expect(p.quote.cacheWritePerMillion == nil, "empty rate stays nil (unknown), not 0")
    expect(p.quote.outputPerMillion == 1.2, "output parsed")
    expect(!p.id.isEmpty, "new custom price gets an id")
case .failure:
    expect(false, "valid custom price rejected")
}
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "  ", modelId: "m", currency: "USD", input: "1", cacheRead: "", cacheWrite: "", output: "")) == .providerRequired, "provider required")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: " ", currency: "USD", input: "1", cacheRead: "", cacheWrite: "", output: "")) == .modelRequired, "model required")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "US1", input: "1", cacheRead: "", cacheWrite: "", output: "")) == .currencyInvalid, "currency must be letters")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "", input: "1", cacheRead: "", cacheWrite: "", output: "")) == .currencyInvalid, "currency required")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "USD", input: "", cacheRead: "", cacheWrite: "", output: "")) == .noRates, "at least one rate required")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "USD", input: "-1", cacheRead: "", cacheWrite: "", output: "")) == .invalidRate(field: .input), "negative rate invalid")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "USD", input: "", cacheRead: "abc", cacheWrite: "", output: "")) == .invalidRate(field: .cacheRead), "non-numeric rate invalid")
expect(failureOf(CustomPriceDraft.make(id: nil, provider: "p", modelId: "m", currency: "USD", input: "", cacheRead: "", cacheWrite: "inf", output: "")) == .invalidRate(field: .cacheWrite), "non-finite rate invalid")
if case .success(let free) = CustomPriceDraft.make(id: "keep-id", provider: "p", modelId: "m", currency: "CNY", input: "0", cacheRead: "", cacheWrite: "", output: "0") {
    expect(free.quote.inputPerMillion == 0 && free.quote.outputPerMillion == 0, "explicit 0 is a valid free rate")
    expect(free.id == "keep-id", "editing keeps the existing id")
} else { expect(false, "zero rates valid") }

// ---------- 4. resolution priority ----------
let live = LivePriceSnapshot(fetchedAt: Date(timeIntervalSince1970: 5000), sourceURL: "https://models.dev/api.json", entries: [
    LiveModelPrice(providerId: "deepseek", providerName: "DeepSeek", modelId: "deepseek-v4-flash", modelName: "DeepSeek V4 Flash",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 0.15, cacheReadPerMillion: 0.003, cacheWritePerMillion: nil, outputPerMillion: 0.6)),
    LiveModelPrice(providerId: "openai", providerName: "OpenAI", modelId: "gpt-5", modelName: "GPT-5",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1.25, cacheReadPerMillion: 0.125, cacheWritePerMillion: nil, outputPerMillion: 10)),
    LiveModelPrice(providerId: "openrouter", providerName: "OpenRouter", modelId: "gpt-5", modelName: "GPT-5 (OR)",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1.5, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 12)),
    LiveModelPrice(providerId: "openrouter", providerName: "OpenRouter", modelId: "same/model", modelName: "Same",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 2)),
    LiveModelPrice(providerId: "groq", providerName: "Groq", modelId: "same/model", modelName: "Same",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 2)),
    LiveModelPrice(providerId: "together", providerName: "Together", modelId: "same/model", modelName: "Same",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 0.5, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 1)),
    LiveModelPrice(providerId: "github-copilot", providerName: "GitHub Copilot", modelId: "copilot-model", modelName: "Copilot Model",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 0.2, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 1)),
    LiveModelPrice(providerId: "relay", providerName: "Relay", modelId: "0rate", modelName: "Zero",
                   quote: PriceQuote(currency: "USD", inputPerMillion: 0, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 0))
])
let seedQuote = PriceQuote(currency: "USD", inputPerMillion: 0.30, cacheReadPerMillion: 0.006, cacheWritePerMillion: nil, outputPerMillion: 1.20)
let seed = ResolvedPriceQuote(quote: seedQuote, source: .builtInSeed, updatedAt: nil, providerLabel: nil,
                              modelLabel: "deepseek-v4-flash", detail: "offline-public-prices-2026-12-23-peak-upper-bound", customId: nil)
let customQuote = PriceQuote(currency: "CNY", inputPerMillion: 2, cacheReadPerMillion: 0.5, cacheWritePerMillion: 2.5, outputPerMillion: 8)
let custom = CustomModelPrice(id: "c1", provider: "DeepSeek", modelId: "deepseek-v4-flash", quote: customQuote,
                              updatedAt: Date(timeIntervalSince1970: 6000), createdAt: Date(timeIntervalSince1970: 5900))

let rCustom = PriceCatalogResolver.resolve(modelId: "deepseek-v4-flash", providerHints: ["deepseek"], live: live, customs: [custom], seed: seed)
expect(rCustom?.source == .custom, "custom beats live and seed")
expect(rCustom?.quote == customQuote && rCustom?.quote.currency == "CNY", "custom quote + currency used verbatim")
expect(rCustom?.updatedAt == Date(timeIntervalSince1970: 6000) && rCustom?.customId == "c1", "custom source time + id kept")

let rLive = PriceCatalogResolver.resolve(modelId: "deepseek-v4-flash", providerHints: ["deepseek"], live: live, customs: [], seed: seed)
expect(rLive?.source == .live, "live beats seed when no custom")
expect(rLive?.quote.inputPerMillion == 0.15 && rLive?.quote.outputPerMillion == 0.6, "live rates used")
expect(rLive?.quote.cacheWritePerMillion == nil, "live missing bucket stays nil (cost() will render —)")
expect(rLive?.updatedAt == Date(timeIntervalSince1970: 5000) && rLive?.providerLabel == "DeepSeek", "live source time + provider kept")

let rSeed = PriceCatalogResolver.resolve(modelId: "deepseek-v4-flash", providerHints: ["deepseek"], live: nil, customs: [], seed: seed)
expect(rSeed?.source == .builtInSeed && rSeed?.quote == seedQuote, "seed used when no custom/live")
expect(PriceCatalogResolver.resolve(modelId: "not-priced", providerHints: ["deepseek"], live: live, customs: [], seed: nil) == nil, "unknown model → nil, never invented")
expect(PriceCatalogResolver.resolve(modelId: "  ", providerHints: [], live: live, customs: [], seed: seed)?.source == .builtInSeed, "blank model id falls back to seed lookup result")

let wildcard = CustomModelPrice(id: "w", provider: "*", modelId: "gpt-5", quote: customQuote, updatedAt: Date(timeIntervalSince1970: 6100))
let scoped = CustomModelPrice(id: "s", provider: "openai", modelId: "gpt-5",
                              quote: PriceQuote(currency: "USD", inputPerMillion: 9, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 9),
                              updatedAt: Date(timeIntervalSince1970: 6200))
expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["OpenAI"], live: live, customs: [wildcard, scoped], seed: nil)?.customId == "s", "provider-scoped custom beats wildcard (case-insensitive)")
expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["openai"], live: live, customs: [wildcard], seed: nil)?.customId == "w", "wildcard provider custom matches")
expect(PriceCatalogResolver.resolve(modelId: " gpt-5 ", providerHints: ["OpenAI"], live: live, customs: [scoped], seed: nil)?.customId == "s", "model id matching trims + folds case")

let otherLabel = CustomModelPrice(id: "u", provider: "My Relay Label", modelId: "gpt-5", quote: customQuote, updatedAt: Date(timeIntervalSince1970: 6300))
expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["openai"], live: live, customs: [otherLabel], seed: nil)?.customId == "u", "unique custom entry for the model id still applies under another provider label")
let otherLabelB = CustomModelPrice(id: "u2", provider: "Second Relay", modelId: "gpt-5",
                                   quote: PriceQuote(currency: "USD", inputPerMillion: 7, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 8),
                                   updatedAt: Date(timeIntervalSince1970: 6400))
expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["openai"], live: live, customs: [otherLabel, otherLabelB], seed: nil)?.source == .live, "conflicting custom entries for another provider fall through to live instead of guessing")
expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["openai"], live: live, customs: [otherLabel, otherLabelB], seed: nil)?.quote.inputPerMillion == 1.25, "fall-through picks the hinted openai live entry")
expect(PriceCatalogResolver.customMatch(modelId: "deepseek-v4-flash-20260101", providerHints: ["deepseek"], customs: [custom]) == nil, "custom model ids match exactly, not by prefix")

expect(PriceCatalogResolver.resolve(modelId: "gpt-5", providerHints: ["openrouter", "openai"], live: live, customs: [], seed: nil)?.quote.inputPerMillion == 1.5, "live tries provider hints in order")
expect(PriceCatalogResolver.resolve(modelId: "copilot-model", providerHints: copilotHints, live: live, customs: [], seed: nil)?.providerLabel == "GitHub Copilot", "folded provider name resolves live price")
expect(PriceCatalogResolver.resolve(modelId: "same/model", providerHints: [], live: live, customs: [], seed: nil) == nil, "model-id-only live match rejects conflicting quotes (no guessing)")
let agreeing = LivePriceSnapshot(fetchedAt: Date(timeIntervalSince1970: 5000), sourceURL: "x", entries: [
    LiveModelPrice(providerId: "a", providerName: "A", modelId: "only/model", modelName: nil,
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 2)),
    LiveModelPrice(providerId: "b", providerName: "B", modelId: "only/model", modelName: nil,
                   quote: PriceQuote(currency: "USD", inputPerMillion: 1, cacheReadPerMillion: nil, cacheWritePerMillion: nil, outputPerMillion: 2))
])
expect(PriceCatalogResolver.resolve(modelId: "only/model", providerHints: [], live: agreeing, customs: [], seed: nil)?.source == .live, "model-id-only live match accepted when every entry agrees")
expect(PriceCatalogResolver.resolve(modelId: "0rate", providerHints: ["relay"], live: live, customs: [], seed: nil)?.quote.inputPerMillion == 0, "published zero survives resolution as 0, not nil")
if let r = PriceCatalogResolver.resolve(modelId: "deepseek-v4-flash", providerHints: ["deepseek"], live: live, customs: [], seed: seed) {
    var buckets = [r.quote.inputPerMillion, r.quote.cacheReadPerMillion, r.quote.cacheWritePerMillion, r.quote.outputPerMillion]
    buckets.append(seed.quote.inputPerMillion)
    expect(buckets.count == 5 && r.quote.cacheWritePerMillion == nil, "unknown bucket is distinguishable from 0 / seed")
}

// ---------- 5. price input parsing helper ----------
let p1 = CustomPriceDraft.parseRate(" 1.25 ")
expect(p1.value == 1.25 && p1.valid, "parseRate trims + parses")
let p2 = CustomPriceDraft.parseRate("  ")
expect(p2.value == nil && p2.valid, "parseRate empty → nil, valid")
let p3 = CustomPriceDraft.parseRate("-0.1")
expect(p3.value == nil && !p3.valid, "parseRate negative → invalid")
let p4 = CustomPriceDraft.parseRate("1,5")
expect(p4.value == nil && !p4.valid, "parseRate comma decimal → invalid (no guessing)")

if failed > 0 {
    print("FAIL: \(failed) of \(checks) checks failed")
    exit(1)
}
print("PASS: \(checks) price catalog assertions")
"""##

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("price-catalog-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
let child = "import Foundation\n" + pureBlock + "\n" + childSource
do {
    try child.write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write extracted price catalog harness: \(error)", false)
    exit(1)
}

let catalogURL = iosRoot.appendingPathComponent("Resources/models-dev-api.json")
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["swift", mainURL.path, catalogURL.path]
do {
    try process.run()
    process.waitUntilExit()
    check("shipping PriceCatalogCore compiles and passes parser / validation / priority checks", process.terminationStatus == 0)
} catch {
    check("launch swift child harness: \(error)", false)
}

print("\n\(failures == 0 ? "PriceCatalogTests passed" : "PriceCatalogTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
