import Foundation

/// Local web-search settings and HTTP adapters. API keys are stored in Keychain
/// and never placed in prompts, request logs, or tool results.
enum WebSearchSettings {
    static let providerKey = "webSearch.api.provider"
    static let sourceKey = "chat.tools.webSearchSource"
    static let overridePrefix = "webSearch.adapterOverride."
    static let providerEnabledPrefix = "webSearch.providerEnabled."
    /// Bumped when the independent Search API credential changes. The agent
    /// loop uses this cheap revision in its per-request availability key so it
    /// does not re-read Keychain on every model iteration.
    @MainActor private(set) static var availabilityRevision: UInt = 0
    private static let keychainInstance = "web-search-global"
    private static let keychainAccount = "web-search-api-key"
    /// Keychain account for a bearer token pasted via "Configure Manually"
    /// (the same literal the provider factory reads).
    static let manualOAuthTokenAccount = "manual-oauth-token"
    static var isConfigured: Bool {
        configuredIndependentProvider != nil
    }
    static var configuredIndependentProvider: String? {
        let selected = provider
        return selected != .none && !apiKey.isEmpty ? selected.rawValue : nil
    }
    static var provider: Provider {
        Provider(rawValue: UserDefaults.standard.string(forKey: providerKey) ?? "tavily") ?? .tavily
    }
    static var apiKey: String { ProviderKeychainHelper.loadOAuthString(instanceId: keychainInstance, account: keychainAccount) ?? "" }
    @MainActor static func saveAPIKey(_ value: String) {
        if value.isEmpty { ProviderKeychainHelper.deleteOAuthString(instanceId: keychainInstance, account: keychainAccount) }
        else { ProviderKeychainHelper.saveOAuthString(value, instanceId: keychainInstance, account: keychainAccount) }
        availabilityRevision &+= 1
    }
    static var source: String { UserDefaults.standard.string(forKey: sourceKey) ?? "follow" }
    static func adapterOverride(providerId: String) -> String {
        UserDefaults.standard.string(forKey: overridePrefix + providerId) ?? "automatic"
    }
    @MainActor static func setAdapterOverride(_ value: String, providerId: String) {
        // Keep legacy matching manual selections enabled when an adapter is changed,
        // including through the shared Search API settings. Never replace an explicit opt-out.
        if WebSearchService.requiresIndependentSearch(providerId: providerId),
           explicitProviderEnabled(providerId: providerId) == nil,
           regionalAdapter(providerId: providerId, override: adapterOverride(providerId: providerId)) != "off" {
            setProviderEnabled(true, providerId: providerId)
        }
        UserDefaults.standard.set(value, forKey: overridePrefix + providerId)
        availabilityRevision &+= 1
    }
    /// Provider-level opt-out. A missing value follows the pre-existing
    /// automatic adapter result (unsupported providers default off).
    @MainActor static func isProviderEnabled(providerId: String) -> Bool {
        if WebSearchService.requiresIndependentSearch(providerId: providerId) {
            return regionalAdapter(providerId: providerId, override: adapterOverride(providerId: providerId)) != "off"
        }
        let explicit = explicitProviderEnabled(providerId: providerId)
        return WebSearchPolicy.providerSearchEnabled(explicitValue: explicit,
                                                      automaticAdapterAvailable: defaultProviderEnabled(providerId: providerId))
    }
    static func explicitProviderEnabled(providerId: String) -> Bool? {
        let key = providerEnabledPrefix + providerId
        return UserDefaults.standard.object(forKey: key).map { _ in UserDefaults.standard.bool(forKey: key) }
    }
    static func regionalAdapter(providerId: String, override: String) -> String {
        let explicit = explicitProviderEnabled(providerId: providerId)
        if explicit == false { return "off" }
        return WebSearchPolicy.regionalAdapter(override: override,
                                               configuredProvider: configuredIndependentProvider,
                                               explicitEnabled: explicit)
    }
    @MainActor static func defaultProviderEnabled(providerId: String) -> Bool {
        guard let instance = ProviderConfigStore.shared.instance(for: providerId) else { return false }
        let modelId = ProviderConfigStore.shared.entries(for: providerId).first?.model.id
        let adapter = WebSearchService.resolvedAdapter(override: adapterOverride(providerId: providerId), instance: instance, modelId: modelId)
        return adapter != "off" && adapterUsableWithoutProviderGate(adapter, instance: instance)
    }
    @MainActor private static func adapterUsableWithoutProviderGate(_ adapter: String, instance: ProviderInstance) -> Bool {
        if WebSearchPolicy.independentAdapters.contains(adapter) { return configuredIndependentProvider == adapter }
        guard WebSearchPolicy.nativeAdapters.contains(adapter),
              WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter,
                                                           providerType: instance.providerType.rawValue,
                                                           customBase: instance.effectiveCustomBaseURL) == nil else { return false }
        if instance.providerType == .openRouter,
           (ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? "").isEmpty,
           !instance.allowsEmptyAPIKey { return false }
        return true
    }
    @MainActor static func isAdapterRoutable(override: String, instance: ProviderInstance, modelId: String?) -> Bool {
        let adapter = WebSearchService.resolvedAdapter(override: override, instance: instance, modelId: modelId)
        guard adapter != "off", !adapter.isEmpty else { return false }
        if WebSearchService.requiresIndependentSearch(providerId: instance.id) { return true }
        return adapterUsableWithoutProviderGate(adapter, instance: instance)
    }
    @MainActor static func setProviderEnabled(_ enabled: Bool, providerId: String) {
        UserDefaults.standard.set(enabled, forKey: providerEnabledPrefix + providerId)
        availabilityRevision &+= 1
    }
    /// Stable, cheap key for the per-request tool-schema/status refresh. It
    /// includes the chosen entry/source and all config/credential/settings
    /// epochs, but deliberately does not resolve adapters or touch Keychain.
    @MainActor static func availabilityKey(currentEntryId: String?, store: ProviderConfigStore = .shared) -> String {
        let candidateIds: [String]
        if source == "follow" {
            candidateIds = currentEntryId.flatMap { store.entry(for: $0) }.map { [$0.providerInstanceId] } ?? []
        } else {
            candidateIds = store.config.modelGroups.first(where: { $0.id == source })?.memberEntryIds.compactMap {
                store.entry(for: $0)?.providerInstanceId
            } ?? []
        }
        let providerSettings = Array(Set(candidateIds)).sorted().map { id in
            let override = UserDefaults.standard.string(forKey: overridePrefix + id) ?? "automatic"
            let enabled = UserDefaults.standard.object(forKey: providerEnabledPrefix + id).map { _ in
                UserDefaults.standard.bool(forKey: providerEnabledPrefix + id) ? "on" : "off"
            } ?? "auto"
            return "\(id)=\(override),\(enabled)"
        }.joined(separator: ";")
        return [currentEntryId ?? "nil", source, AgentToolSwitch.webSearch.isEnabled ? "global-on" : "global-off",
                String(store.configRevision), String(store.authRevision), String(availabilityRevision),
                UserDefaults.standard.string(forKey: providerKey) ?? "tavily", providerSettings].joined(separator: "|")
    }
    @MainActor static var anyNativeAdapterAvailable: Bool {
        let store = ProviderConfigStore.shared
        // Any configured model whose provider resolves to a usable native
        // adapter (explicit override, or an address/sign-in-aware Automatic).
        if store.config.modelEntries.contains(where: { entry in
            guard let instance = store.instance(for: entry.providerInstanceId), instance.isEnabled,
                  !WebSearchService.requiresIndependentSearch(providerId: instance.id),
                  isProviderEnabled(providerId: instance.id) else { return false }
            let resolved = WebSearchService.resolvedAdapter(override: adapterOverride(providerId: instance.id), instance: instance, modelId: entry.model.id)
            guard WebSearchPolicy.nativeAdapters.contains(resolved) else { return false }
            return isAdapterUsable(override: adapterOverride(providerId: instance.id), instance: instance, modelId: entry.model.id)
        }) { return true }
        // Fallback for an enabled provider with no model entry yet (explicit
        // override only: Automatic needs a concrete model id).
        return store.config.instances.contains { instance in
            guard instance.isEnabled, !WebSearchService.requiresIndependentSearch(providerId: instance.id),
                  isProviderEnabled(providerId: instance.id) else { return false }
            let resolved = WebSearchService.resolvedAdapter(override: adapterOverride(providerId: instance.id), instance: instance, modelId: nil)
            guard WebSearchPolicy.nativeAdapters.contains(resolved) else { return false }
            return isAdapterUsable(override: adapterOverride(providerId: instance.id), instance: instance, modelId: nil)
        }
    }
    @available(*, deprecated, renamed: "anyNativeAdapterAvailable")
    @MainActor static var currentModelHasAdapter: Bool { anyNativeAdapterAvailable }
    @MainActor static func isAvailable(currentEntryId: String?) -> Bool {
        resolveSourceAvailability(currentEntryId: currentEntryId).isAvailable
    }

    struct SourceAvailability {
        let sourceName: String
        let entries: [ModelEntry]
        let reason: String
        let isPreview: Bool
        var isAvailable: Bool { !entries.isEmpty }
    }

    /// Resolve settings and runtime from the same candidate list. The fallback
    /// order is only from the explicitly selected source; `follow` stays on the
    /// current chat model. Group order is retained for compatibility with the
    /// source picker contract and is never expanded to another group/source.
    @MainActor static func resolveSourceAvailability(currentEntryId: String?, store: ProviderConfigStore = .shared) -> SourceAvailability {
        guard AgentToolSwitch.webSearch.isEnabled else {
            return SourceAvailability(sourceName: AppLocalized("Web Search"), entries: [],
                                      reason: AppLocalized("Web Search is turned off."), isPreview: currentEntryId == nil)
        }
        if source == "follow" {
            guard let currentEntryId, let entry = store.entry(for: currentEntryId) else {
                return SourceAvailability(sourceName: AppLocalized("Follow Current Model"), entries: [],
                                          reason: AppLocalized("Availability depends on the current chat model."), isPreview: currentEntryId == nil)
            }
            let reason = candidateUnavailableReason(entry, store: store)
            return SourceAvailability(sourceName: AppLocalized("Follow Current Model"),
                                      entries: reason == nil ? [entry] : [],
                                      reason: reason ?? String(format: AppLocalized("Ready: %@."), store.instance(for: entry.providerInstanceId)?.label ?? entry.model.displayName),
                                      isPreview: false)
        }
        guard let group = store.config.modelGroups.first(where: { $0.id == source }) else {
            return SourceAvailability(sourceName: AppLocalized("Selected model group"), entries: [],
                                      reason: AppLocalized("The selected model group is no longer available."), isPreview: currentEntryId == nil)
        }
        let candidates = group.memberEntryIds.compactMap { store.entry(for: $0) }
        guard !candidates.isEmpty else {
            return SourceAvailability(sourceName: group.name, entries: [], reason: AppLocalized("This model group has no entries."), isPreview: currentEntryId == nil)
        }
        var usable: [ModelEntry] = []
        var lastReason = AppLocalized("No enabled model has a usable Web Search backend.")
        for entry in candidates {
            if let unavailable = candidateUnavailableReason(entry, store: store) {
                lastReason = unavailable
            } else {
                usable.append(entry)
            }
        }
        if let first = usable.first {
            let label = store.instance(for: first.providerInstanceId)?.label ?? first.model.displayName
            let availableNames = usable.compactMap { store.instance(for: $0.providerInstanceId)?.label }
            let readyReason = String(format: AppLocalized("Ready: %@."), label)
            let groupReason = usable.count > 1
                ? AppLocalized("If this search fails, the selected group tries available members in configured order; each request may incur separate charges.")
                : AppLocalized("No other available model in the selected group will be tried.")
            return SourceAvailability(sourceName: group.name, entries: usable,
                                      reason: readyReason + " " + groupReason + (availableNames.isEmpty ? "" : " " + String(format: AppLocalized("Available providers: %@."), availableNames.joined(separator: ", "))),
                                      isPreview: currentEntryId == nil)
        }
        return SourceAvailability(sourceName: group.name, entries: [], reason: lastReason, isPreview: currentEntryId == nil)
    }

    /// The settings screen has no session. Resolve exactly one new-chat
    /// default, never an unrelated provider just because it offers search.
    @MainActor static func resolvePreviewAvailability(store: ProviderConfigStore = .shared) async -> SourceAvailability {
        let follows = source == "follow"
        let entry = follows && AgentToolSwitch.webSearch.isEnabled
            ? await AIChatViewModel.defaultEntryPreview(store: store)?.entry : nil
        let status = resolveSourceAvailability(currentEntryId: entry?.id, store: store)
        return SourceAvailability(sourceName: status.sourceName, entries: status.entries,
                                  reason: status.reason, isPreview: source == "follow")
    }

    @MainActor static func candidateUnavailableReason(_ entry: ModelEntry, store: ProviderConfigStore) -> String? {
        do { try Task.checkCancellation() } catch { return AppLocalized("Search cancelled.") }
        guard let instance = store.instance(for: entry.providerInstanceId) else {
            return AppLocalized("A model's provider is unavailable.")
        }
        guard !entry.isHidden else { return AppLocalized("This model is hidden.") }
        guard instance.isEnabled else { return String(format: AppLocalized("%@ is disabled."), instance.label) }
        let override = adapterOverride(providerId: instance.id)
        let adapter = WebSearchService.resolvedAdapter(override: override, instance: instance, modelId: entry.model.id)
        guard adapter != "off", !adapter.isEmpty else {
            return String(format: AppLocalized("Web Search is off for %@."), instance.label)
        }
        // For a subscription the resolved adapter already includes opt-in and Search API readiness.
        if WebSearchService.requiresIndependentSearch(providerId: instance.id) { return nil }
        guard isAdapterUsable(override: override, instance: instance, modelId: entry.model.id) else {
            return String(format: AppLocalized("No usable search backend for %@. Check its API address, sign-in, provider search switch, and Search API key."), instance.label)
        }
        return nil
    }

    /// Offer only enabled, routable adapters. A relay with unknown capabilities
    /// can still be selected manually, but known endpoint mismatches cannot.
    @MainActor static func isAdapterUsable(override: String, instance: ProviderInstance, modelId: String?) -> Bool {
        if WebSearchService.requiresIndependentSearch(providerId: instance.id) {
            return isAdapterRoutable(override: override, instance: instance, modelId: modelId)
        }
        guard isProviderEnabled(providerId: instance.id) else { return false }
        return isAdapterRoutable(override: override, instance: instance, modelId: modelId)
    }

    enum Provider: String, CaseIterable, Identifiable {
        case tavily, brave, exa, none
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tavily: return "Tavily"
            case .brave: return "Brave Search"
            case .exa: return "Exa"
            case .none: return "Not configured"
            }
        }
        var keyPlaceholder: String { self == .brave ? "Brave Search API key" : "API key" }
    }
}

enum WebSearchService {
    struct Result { let output: String; let success: Bool }

    /// Session-scoped, persisted attribution for actual outbound search calls.
    /// No query or result data is retained; this is only billing/accounting
    /// metadata. Unknown costs remain unknown to the caller.
    struct Attribution: Codable, Equatable {
        var totalRequests: Int = 0
        var independentRequests: Int = 0
        var providers: [String: Int] = [:]
        var independentBudget: Int = 0
    }

    enum AttributionStore {
        private static let prefix = "webSearch.attribution.v1."
        static func record(sessionId: String?, provider: String, independent: Bool, budget: Int) {
            guard let sessionId, !sessionId.isEmpty else { return }
            let key = prefix + sessionId
            let defaults = UserDefaults.standard
            var value = defaults.data(forKey: key).flatMap {
                try? JSONDecoder().decode(Attribution.self, from: $0)
            } ?? Attribution()
            guard value.totalRequests < 100_000 else { return }
            value.totalRequests += 1
            if independent { value.independentRequests += 1; value.independentBudget += max(0, budget) }
            value.providers[provider, default: 0] += 1
            if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
        }
        static func snapshot(sessionId: String?) -> Attribution? {
            guard let sessionId, !sessionId.isEmpty else { return nil }
            return UserDefaults.standard.data(forKey: prefix + sessionId).flatMap {
                try? JSONDecoder().decode(Attribution.self, from: $0)
            }
        }
    }

    /// Official 1.17 wording for "nothing can search for this model".
    static let unavailableText = "Error: web search is not available - no Web Search group is set and this model's provider has no search adapter."

    // MARK: - Settings → adapter resolution

    @MainActor static func automaticAdapter(instance: ProviderInstance, modelId: String?) -> String {
        WebSearchPolicy.automaticAdapter(providerType: instance.providerType.rawValue,
                                         customBase: instance.effectiveCustomBaseURL,
                                         credentialType: instance.credentialType.rawValue,
                                         modelId: modelId ?? "",
                                         hasManualToken: hasManualOAuthToken(instance: instance))
    }

    static func requiresIndependentSearch(providerId: String) -> Bool {
        R26Pool.region(providerId) != nil || R25Buddy.accountID(providerId) != nil
    }

    @MainActor static func resolvedAdapter(override: String, instance: ProviderInstance, modelId: String?) -> String {
        if requiresIndependentSearch(providerId: instance.id) {
            return WebSearchSettings.regionalAdapter(providerId: instance.id, override: override)
        }
        return WebSearchPolicy.resolvedAdapter(override: override,
                                        providerType: instance.providerType.rawValue,
                                        customBase: instance.effectiveCustomBaseURL,
                                        credentialType: instance.credentialType.rawValue,
                                        modelId: modelId ?? "",
                                        hasManualToken: hasManualOAuthToken(instance: instance))
    }

    static func hasManualOAuthToken(instance: ProviderInstance) -> Bool {
        guard instance.credentialType == .oauth else { return false }
        return !(ProviderKeychainHelper.loadOAuthString(instanceId: instance.id,
                                                        account: WebSearchSettings.manualOAuthTokenAccount) ?? "").isEmpty
    }

    // MARK: - Entry point

    @MainActor static func search(argsJson: String, currentEntryId: String? = nil,
                                  sessionId: String? = nil) async -> Result {
        guard let data = argsJson.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return Result(output: "Error: web_search needs a non-empty query.", success: false)
        }
        let rawCount: Int = (args["max_results"] as? NSNumber)?.intValue
            ?? ((args["max_results"] as? String).flatMap { Int($0) } ?? 5)
        let count = WebSearchPolicy.clampedResultCount(rawCount)
        let follow = WebSearchSettings.source == "follow"
        let selected = WebSearchSettings.resolveSourceAvailability(currentEntryId: currentEntryId)
        let candidates = selected.entries
        guard !candidates.isEmpty else {
            return Result(output: "Error: \(selected.reason)", success: false)
        }
        let store = ProviderConfigStore.shared
        var errors: [String] = []
        // [R18-N1] One dedupe ledger and one wall-clock budget for THIS call.
        //
        // The loop below is sequential on purpose: several paid sources are
        // never raced against each other, so a turn cannot buy three answers
        // for one question. What it can still do is ask the SAME question
        // twice — a Search API group whose five members all resolve to the
        // global Tavily key, or two entries of one provider resolving to the
        // same native adapter on the same route. The deduper answers exactly
        // that question and nothing broader: adapter + config generation +
        // route + query + result count. Two different native adapters, or two
        // providers, are different requests and keep their attempt AND their
        // order.
        var deduper = WebSearchAttemptDeduper()
        var budget = WebSearchBudget()
        let configGeneration = store.configRevision
        /// The route an adapter actually uses, read from the same snapshot the
        /// session factory reads. Independent APIs are app traffic without a
        /// provider tag (`NetworkSessionFactory.plain()` follows the ambient
        /// tag, i.e. the default route).
        let independentRoute = WebSearchAttemptDeduper.normalizeRoute(
            NetworkRuntime.shared.snapshot.route(for: NetworkSessionFactory.ambientTag).raw)
        for entry in candidates {
            do { try budget.checkCancellation() } catch { return Result(output: "Search cancelled.", success: false) }
            guard AgentToolSwitch.webSearch.isEnabled else {
                return Result(output: AppLocalized("Web Search is turned off."), success: false)
            }
            guard let instance = store.instance(for: entry.providerInstanceId) else {
                errors.append(AppLocalized("Provider is unavailable.")); continue
            }
            guard instance.isEnabled else { errors.append(String(format: AppLocalized("%@ is disabled."), instance.label)); continue }
            let override = WebSearchSettings.adapterOverride(providerId: instance.id)
            let adapter = resolvedAdapter(override: override, instance: instance, modelId: entry.model.id)
            if let unavailable = WebSearchSettings.candidateUnavailableReason(entry, store: store) {
                errors.append(unavailable)
                if follow { return Result(output: "Error: \(unavailable)", success: false) }
                continue
            }
            // Cancellation and the call's total budget are checked before every
            // attempt: a stopped turn must not send another request just
            // because another candidate is left in the list.
            do { try budget.checkCancellation() } catch { return Result(output: "Search cancelled.", success: false) }
            if budget.isExhausted {
                errors.append("web search ran out of time before \(instance.label)")
                break
            }
            if WebSearchPolicy.independentAdapters.contains(adapter) {
                guard WebSearchSettings.configuredIndependentProvider == adapter else {
                    errors.append("\(instance.label): Search API not configured"); continue
                }
                // Every independent adapter reads the same global provider and
                // key, so a repeat here is the same paid request.
                let key = WebSearchAttemptDeduper.key(adapter: adapter,
                                                      configGeneration: configGeneration,
                                                      route: independentRoute,
                                                      query: query,
                                                      resultCount: count)
                guard deduper.begin(key) else {
                    errors.append("\(instance.label): same \(adapter) request already attempted in this call")
                    continue
                }
                let result = await searchIndependent(query: query, count: count,
                                                      provider: WebSearchSettings.Provider(rawValue: adapter) ?? .none,
                                                      budget: budget, sessionId: sessionId)
                switch result {
                case .cancelled: return Result(output: "Search cancelled.", success: false)
                case .success(let output): return Result(output: output, success: true)
                // A 2xx with no hits is a successful search that found nothing;
                // it must not trigger the next paid request.
                case .empty: return Result(output: "No search results found.", success: true)
                case .failure(let message): errors.append(message)
                // Out of time is not a provider failure, but the loop ends the
                // same way: this candidate recorded why it was never asked.
                case .outOfTime(let message): errors.append(message)
                }
            } else if WebSearchPolicy.nativeAdapters.contains(adapter) {
                // Native search is provider-hosted. The same provider/adapter
                // route is deduped exactly once per query in this call.
                let route = NetworkSessionFactory.tag(forProvider: instance.id)
                let key = WebSearchAttemptDeduper.key(adapter: adapter,
                                                      configGeneration: configGeneration,
                                                      route: route,
                                                      query: query,
                                                      resultCount: count)
                guard deduper.begin(key) else {
                    errors.append("\(instance.label): same \(adapter) request already attempted in this call")
                    continue
                }
                let result = await searchNative(query: query, count: count, entry: entry,
                                                instance: instance, adapter: adapter, budget: budget,
                                                sessionId: sessionId)
                switch result {
                case .cancelled: return Result(output: "Search cancelled.", success: false)
                case .success(let output): return Result(output: output, success: true)
                case .empty: return Result(output: "No search results found.", success: true)
                case .failure(let message): errors.append(message)
                case .outOfTime(let message): errors.append(message)
                }
            } else {
                errors.append("\(instance.label): no compatible Web Search adapter")
            }
        }
        if errors.isEmpty { return Result(output: unavailableText, success: false) }
        return Result(output: "Error: all Web Search sources failed. " + errors.joined(separator: " | "), success: false)
    }

    // MARK: - Native (provider-hosted) search

    private struct NativeCredential {
        enum Kind { case apiKey, manualToken, oauthSignIn }
        let token: String
        let kind: Kind
        var isSignIn: Bool { kind == .oauthSignIn }
    }

    private struct NativeSearchError: Error { let message: String }

    private struct NativePrepared {
        var request: URLRequest
        let secrets: [String]
    }

    /// In-loop outcome of ONE adapter attempt. Distinct cases on purpose: the
    /// R16 code folded "cancelled", "out of time" and "this adapter failed" into
    /// one `success == false` result, so a stopped turn kept walking the
    /// candidate list and an empty answer was indistinguishable from an error.
    enum AttemptResult {
        case success(String)
        /// The adapter answered, with nothing to cite.
        case empty(String)
        /// This adapter failed; the loop may try the next DISTINCT candidate.
        case failure(String)
        /// The turn was cancelled: no further request may be sent.
        case cancelled
        /// This call's total budget is spent: no further request may be sent.
        case outOfTime(String)
    }

    private static func searchNative(query: String, count: Int, entry: ModelEntry,
                                     instance: ProviderInstance, adapter: String,
                                     budget: WebSearchBudget, sessionId: String?) async -> AttemptResult {
        do {
            var prepared = try await buildNativeRequest(query: query, count: count, entry: entry,
                                                        instance: instance, adapter: adapter)
            // Credentials/URL resolution may have awaited (token refresh);
            // stop before the request leaves the device if the turn is gone.
            try budget.checkCancellation()
            // The adapter's own timeout, capped by what is left of the call.
            guard let timeout = budget.slice(perAttempt: 45) else {
                return .outOfTime("web search ran out of time before \(adapter) could be asked")
            }
            prepared.request.timeoutInterval = timeout
            // Settings → Network: a provider-tagged session follows that
            // provider's route (Direct returns the shared session unchanged).
            let session = NetworkSessionFactory.plain(tag: NetworkSessionFactory.tag(forProvider: instance.id))
            AttributionStore.record(sessionId: sessionId, provider: adapter, independent: false, budget: count)
            let first = try await perform(prepared.request, session: session)
            try budget.checkCancellation()
            var data = first.0
            guard var http = first.1 as? HTTPURLResponse else {
                return .failure("Error: \(adapter) Web Search returned no HTTP response.")
            }
            var firstErrorDetail: String?
            // Anthropic's web search tool is GA (`web_search_20250305`) and the
            // normal request carries no beta header. Some deployments still
            // gate it behind `web-search-2025-03-05`; retry once, only when a
            // 400/404 body explicitly points at that beta/tool rejection.
            if adapter == "anthropic",
               WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: http.statusCode, body: data) {
                firstErrorDetail = WebSearchPolicy.errorDetail(from: data, secrets: prepared.secrets)
                var retryRequest = prepared.request
                let existingBeta = retryRequest.value(forHTTPHeaderField: WebSearchPolicy.anthropicBetaHeaderName)
                retryRequest.setValue(WebSearchPolicy.anthropicBetaHeaderValue(existing: existingBeta),
                                      forHTTPHeaderField: WebSearchPolicy.anthropicBetaHeaderName)
                // The explicit beta rejection keeps its ONE retry, but only
                // while the call still has time and was not cancelled.
                try budget.checkCancellation()
                guard let retryTimeout = budget.slice(perAttempt: 45) else {
                    return .outOfTime("web search ran out of time before the \(adapter) beta retry")
                }
                retryRequest.timeoutInterval = retryTimeout
                do {
                    AttributionStore.record(sessionId: sessionId, provider: adapter, independent: false, budget: count)
                    let retry = try await perform(retryRequest, session: session)
                    try budget.checkCancellation()
                    if let retryHTTP = retry.1 as? HTTPURLResponse {
                        data = retry.0
                        http = retryHTTP
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let retryError as URLError where retryError.code == .cancelled {
                    // A stopped chat turn must stop the retry too.
                    throw retryError
                } catch {
                    // A transport failure on the single retry must not hide the
                    // provider's original, more precise 400/404 rejection.
                }
            }
            guard (200..<300).contains(http.statusCode) else {
                let retryDetail = WebSearchPolicy.errorDetail(from: data, secrets: prepared.secrets)
                // Never hide an informative first rejection if the retry came
                // back with an empty body.
                let detail = retryDetail.isEmpty ? (firstErrorDetail ?? "") : retryDetail
                let suffix = detail.isEmpty ? "" : " — \(detail)"
                // 401/403/429/5xx and plain parameter errors land here and are
                // NOT retried: only the explicit beta rejection above is, once.
                return .failure("Error: \(adapter) Web Search returned HTTP \(http.statusCode)\(suffix).")
            }
            let parsed = WebSearchPolicy.parseNative(data, adapter: adapter)
            let text = WebSearchPolicy.formatNative(parsed)
            // A 2xx with no extractable result is an EMPTY answer, not a
            // failure: it must not spend the next candidate's paid request.
            return text.isEmpty ? .empty(adapter) : .success(text)
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch let error as NativeSearchError {
            return .failure("Error: \(error.message)")
        } catch {
            return .failure("Error: \(adapter) Web Search failed (\(error.localizedDescription)).")
        }
    }

    /// Credential resolution mirrors the chat provider factory: API key, then a
    /// manually pasted bearer token; sign-in OAuth is only used where the
    /// provider's native search accepts a plain bearer (xAI / Kimi). Claude
    /// Code, Codex, Gemini Cloud Code and Copilot sign-ins return a precise
    /// "not supported" message instead of a misleading "API key unavailable".
    private static func resolveCredential(instance: ProviderInstance, providerType: ProviderType) async throws -> NativeCredential {
        // OpenRouter's OAuth flow exchanges for a permanent API key stored in
        // the API-key slot (OpenRouterOAuthManager), so always read that first.
        if providerType == .openRouter {
            if let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id), !key.isEmpty {
                return NativeCredential(token: key, kind: .apiKey)
            }
            if instance.allowsEmptyAPIKey { return NativeCredential(token: "", kind: .apiKey) }
            throw NativeSearchError(message: "provider API key is unavailable.")
        }
        switch instance.credentialType {
        case .apiKey:
            let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) ?? ""
            if key.isEmpty && !instance.allowsEmptyAPIKey {
                throw NativeSearchError(message: "provider API key is unavailable.")
            }
            return NativeCredential(token: key, kind: .apiKey)
        case .oauth:
            if let manual = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: WebSearchSettings.manualOAuthTokenAccount), !manual.isEmpty {
                return NativeCredential(token: manual, kind: .manualToken)
            }
            switch providerType {
            case .xAI:
                let token = try await XAIOAuthManager.shared.validAccessToken(instanceId: instance.id)
                return NativeCredential(token: token, kind: .oauthSignIn)
            case .kimiCode:
                let token = try await KimiOAuthManager.shared.validAccessToken(instanceId: instance.id)
                return NativeCredential(token: token, kind: .oauthSignIn)
            case .anthropic:
                throw NativeSearchError(message: "Anthropic OAuth (Claude Code) sign-in does not support native Web Search in this build; add an API key for the provider or use a Search API / a model group.")
            case .gemini:
                throw NativeSearchError(message: "Gemini OAuth (Cloud Code Assist) sign-in does not support native Web Search in this build; add an API key for the provider or use a Search API / a model group.")
            case .openAI, .openAIResponses:
                throw NativeSearchError(message: "OpenAI OAuth (Codex) sign-in does not support native Web Search in this build; add an API key for the provider or use a Search API / a model group.")
            case .githubCopilot:
                throw NativeSearchError(message: "GitHub Copilot sign-in does not provide a native Web Search tool; use a Search API or a model group.")
            case .antigravity, .openRouter, .unsupported:
                throw NativeSearchError(message: "\(providerType.displayName) sign-in does not support native Web Search; use a Search API or a model group.")
            }
        }
    }

    private static func applyOpenAIAuth(_ request: inout URLRequest, instance: ProviderInstance, credential: NativeCredential) {
        let azure = instance.azureMode && (instance.providerType == .openAI || instance.providerType == .openAIResponses)
        if azure {
            request.setValue(credential.token, forHTTPHeaderField: "api-key")
        } else if !credential.token.isEmpty {
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        }
    }

    private static func buildNativeRequest(query: String, count: Int, entry: ModelEntry,
                                           instance: ProviderInstance, adapter: String) async throws -> NativePrepared {
        guard !requiresIndependentSearch(providerId: instance.id) else {
            throw NativeSearchError(message: "Subscription providers require an independent Search API.")
        }
        let modelId = entry.model.id
        let providerType = instance.providerType
        let customBase = instance.effectiveCustomBaseURL
        // Explicit override to a native adapter that the provider's known
        // official endpoint does not speak: fail before sending a request
        // instead of letting the server reject the body dialect. Custom
        // relay hosts and independent Search APIs are never rejected here.
        if let mismatch = WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter,
                                                                       providerType: providerType.rawValue,
                                                                       customBase: customBase) {
            throw NativeSearchError(message: mismatch)
        }
        let credential = try await resolveCredential(instance: instance, providerType: providerType)
        let secrets = credential.token.isEmpty ? [] : [credential.token]

        var urlString: String
        switch adapter {
        case "anthropic":
            urlString = WebSearchPolicy.anthropicMessagesURL(customBase: customBase, appendV1Suffix: instance.appendV1Suffix)
        case "openaiResponses", "openaiChat", "openRouter", "xAI":
            guard let url = WebSearchPolicy.openAIURL(providerType: providerType.rawValue,
                                                      customBase: customBase,
                                                      appendV1Suffix: instance.appendV1Suffix,
                                                      modelId: modelId,
                                                      adapter: adapter,
                                                      azureMode: instance.azureMode) else {
                throw NativeSearchError(message: "\(adapter) Web Search could not build a request URL.")
            }
            urlString = url
        case "gemini":
            urlString = WebSearchPolicy.geminiGenerateURL(customBase: customBase, modelId: modelId)
            let officialGemini = WebSearchPolicy.host(WebSearchPolicy.geminiBase(customBase: customBase)) == "generativelanguage.googleapis.com"
            if credential.kind != .oauthSignIn && !officialGemini && !credential.token.isEmpty {
                // GeminiProvider authenticates custom bases with ?key=; mirror
                // that here and also send the header below, so a relay that
                // reads either style accepts the request.
                let separator = urlString.contains("?") ? "&" : "?"
                let encoded = credential.token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? credential.token
                urlString += separator + "key=" + encoded
            }
        default:
            throw NativeSearchError(message: "\(adapter) Web Search is not supported.")
        }
        guard let url = URL(string: urlString) else {
            throw NativeSearchError(message: "Invalid Web Search URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(MinisUserAgent.default, forHTTPHeaderField: "User-Agent")

        var body: [String: Any] = [:]
        switch adapter {
        case "anthropic":
            switch credential.kind {
            case .apiKey:
                // Some Anthropic-compatible instances permit an empty key; do
                // not send a syntactically present but empty authentication header.
                if !credential.token.isEmpty {
                    request.setValue(credential.token, forHTTPHeaderField: "x-api-key")
                }
            case .manualToken:
                // Same dual-auth shape as AnthropicProvider's manual-token path:
                // proxies accept either x-api-key or Authorization: Bearer.
                request.setValue(credential.token, forHTTPHeaderField: "x-api-key")
                request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
            case .oauthSignIn:
                throw NativeSearchError(message: "Anthropic OAuth (Claude Code) sign-in does not support native Web Search in this build; add an API key for the provider or use a Search API / a model group.")
            }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            // `web_search_20250305` is a GA server-tool type. R12 also sent it
            // as an `anthropic-beta` flag, which is not a valid beta name; the
            // dated tool type needs no beta header.
            body = [
                "model": modelId,
                "max_tokens": 1800,
                "messages": [["role": "user", "content": query]],
                "tools": [["type": "web_search_20250305", "name": "web_search", "max_uses": count]],
            ]
        case "openaiResponses":
            applyOpenAIAuth(&request, instance: instance, credential: credential)
            body = [
                "model": modelId,
                "input": query,
                "tools": [["type": "web_search"]],
                "max_output_tokens": 1800,
            ]
        case "openaiChat", "openRouter", "xAI":
            applyOpenAIAuth(&request, instance: instance, credential: credential)
            let dialect = adapter == "openRouter" ? "openrouter" : (adapter == "xAI" ? "xai" : WebSearchPolicy.chatDialect(providerType: providerType.rawValue, customBase: customBase))
            body = [
                "model": modelId,
                "messages": [["role": "user", "content": query]],
            ]
            body[WebSearchPolicy.chatTokenField(providerType: providerType.rawValue, customBase: customBase)] = 1800
            switch dialect {
            case "openrouter":
                // OpenRouter's web plugin (the alternative is a `:online`
                // model suffix, which would change the model id).
                body["plugins"] = [["id": "web", "max_results": count]]
            case "xai":
                // xAI Live Search is driven by search_parameters, not by
                // OpenAI's web_search_options.
                body["search_parameters"] = ["mode": "auto", "return_citations": true]
            default:
                body["web_search_options"] = ["search_context_size": "medium"]
            }
        case "gemini":
            guard credential.kind != .oauthSignIn else {
                throw NativeSearchError(message: "Gemini OAuth (Cloud Code Assist) sign-in does not support native Web Search in this build; add an API key for the provider or use a Search API / a model group.")
            }
            // Header auth keeps the key out of the URL (and logs). Custom bases
            // also carry ?key= above, mirroring GeminiProvider.
            request.setValue(credential.token, forHTTPHeaderField: "x-goog-api-key")
            body = [
                "contents": [["role": "user", "parts": [["text": query]]]],
                "tools": [["googleSearch": [:]]],
                "generationConfig": ["maxOutputTokens": 1800],
            ]
        default:
            throw NativeSearchError(message: "\(adapter) Web Search is not supported.")
        }
        // Provider-level extra headers (mirrors LLMProviderFactory).
        if providerType == .openRouter {
            request.setValue("https://github.com/OpenMinis/OpenMinis", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("Minis App", forHTTPHeaderField: "X-Title")
        }
        if providerType == .githubCopilot {
            for (key, value) in CopilotConstants.baseHeaders { request.setValue(value, forHTTPHeaderField: key) }
            for (key, value) in CopilotConstants.perRequestHeaders(forBody: body) { request.setValue(value, forHTTPHeaderField: key) }
        }
        // A per-provider custom User-Agent only applies to custom-base relay
        // instances, and never to an OAuth sign-in whose client identity is
        // protocol-required (same rule as applyCustomUserAgent).
        if !credential.isSignIn, instance.supportsCustomUserAgent, let ua = instance.effectiveCustomUserAgent {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        // Per-model custom headers, applied last; reserved auth/content headers
        // are refused exactly as in LLMProviderFactory.applyModelOverrides.
        for (key, value) in WebSearchPolicy.filteredCustomHeaders(entry.overrides.customHeaders) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return NativePrepared(request: request, secrets: secrets)
    }

    // MARK: - Independent Search APIs (Tavily / Brave / Exa)

    private static func searchIndependent(query: String, count: Int, provider: WebSearchSettings.Provider,
                                          budget: WebSearchBudget, sessionId: String?) async -> AttemptResult {
        guard AgentToolSwitch.webSearch.isEnabled else {
            return .failure(AppLocalized("Web Search is turned off."))
        }
        let key = WebSearchSettings.apiKey
        guard WebSearchSettings.provider == provider, !key.isEmpty else {
            return .failure("Error: Search API is not configured for this adapter.")
        }
        do {
            var request: URLRequest
            switch provider {
            case .tavily:
                request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["api_key": key, "query": query, "max_results": count, "search_depth": "basic"])
            case .brave:
                var components = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
                components.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "count", value: String(count))]
                request = URLRequest(url: components.url!)
                request.setValue(key, forHTTPHeaderField: "X-Subscription-Token")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
            case .exa:
                request = URLRequest(url: URL(string: "https://api.exa.ai/search")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "numResults": count, "contents": ["text": true]])
            case .none:
                return .failure("Error: no Search API selected.")
            }
            // Keep the R16 timeout unless this call's budget is smaller.
            guard let timeout = budget.slice(perAttempt: 30) else {
                return .outOfTime("web search ran out of time before the Search API could be asked")
            }
            request.timeoutInterval = timeout
            // Independent APIs are app traffic without a provider tag: follow
            // the ambient tag (defaults to the Default Route).
            let session = NetworkSessionFactory.plain()
            AttributionStore.record(sessionId: sessionId, provider: provider.rawValue, independent: true, budget: count)
            let (responseData, response) = try await perform(request, session: session)
            try budget.checkCancellation()
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                let detail = WebSearchPolicy.errorDetail(from: responseData, secrets: [key])
                let suffix = detail.isEmpty ? "" : " — \(detail)"
                // 401/429/5xx: reported, never retried behind the user's back.
                return .failure("Error: Search API returned HTTP \(status). Check the provider and API key.\(suffix)")
            }
            let items = WebSearchPolicy.independentItems(responseData, provider: provider.rawValue)
            guard !items.isEmpty else { return .empty(provider.rawValue) }
            return .success(WebSearchPolicy.formatIndependent(items, count: count))
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch {
            return .failure("Error: web search failed (\(error.localizedDescription)).")
        }
    }

    // MARK: - HTTP (iOS 14 compatible, cancellable)

    private final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var cancelled = false
        func set(_ task: URLSessionDataTask) {
            lock.lock(); self.task = task; let alreadyCancelled = cancelled; lock.unlock()
            if alreadyCancelled { task.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true; let current = task; lock.unlock()
            current?.cancel()
        }
    }

    /// `URLSession.data(for:)` is iOS 15+, so bridge the iOS 14-compatible
    /// completion-handler API instead. Stopping a chat turn also cancels the
    /// in-flight search request.
    private static func perform(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        // [R19.2 E3] Native and independent Web Search share this one HTTP
        // exchange. Hold the network lease only around the request itself:
        // credential resolution / OAuth refresh (buildNativeRequest) and
        // response parsing run outside it, and a cancelled turn waiting for a
        // slot throws CancellationError (the callers map it to `.cancelled`).
        try await HeavyResourceScheduler.shared.withLease(.network) {
            let box = CancellationBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task = session.dataTask(with: request) { data, response, error in
                        if let error = error { continuation.resume(throwing: error); return }
                        guard let data = data, let response = response else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                            return
                        }
                        continuation.resume(returning: (data, response))
                    }
                    box.set(task)
                    task.resume()
                }
            } onCancel: {
                box.cancel()
            }
        }
    }
}
