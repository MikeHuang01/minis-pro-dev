#!/usr/bin/env swift
// R19.7 provider-detail Web Search and definition-picker source contracts.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let detail = readIOS("Views/Providers/ProviderInstanceDetailView.swift")
let service = readIOS("Agent/WebSearch/WebSearchService.swift")
let policy = readIOS("Agent/WebSearch/WebSearchPolicy.swift")
let sections = readIOS("R20UI/R29adv41ProviderSettings.swift")
let workBuddy = readIOS("R20UI/R28AdvancedSections.swift")
let native = sections.range(of: "struct R29adv41ProviderWebSearchSection:")
    .map { String(sections[$0.lowerBound...]) } ?? ""
let definitions = sourceSlice(detail, from: "private func providerDefinitionSection(",
                              to: "// MARK: - Credential Section")
let timeout = sourceSlice(sections, from: "private func responseIdleTimeoutSection(",
                          to: "/// Out-of-range or non-numeric input")
func pickerSource(in source: String, label: String) -> String {
    guard let start = source.range(of: "Text(AppLocalized(\"\(label)\"))"),
          let picker = source.range(of: "Picker(selection: Binding(", range: source.startIndex..<start.lowerBound),
          let end = source.range(of: ".foregroundStyle(.secondary)", range: start.upperBound..<source.endIndex) else { return "" }
    return String(source[picker.lowerBound..<end.upperBound])
}
func sourceSlice(_ source: String, from start: String, to end: String) -> String {
    guard let a = source.range(of: start),
          let b = source.range(of: end, range: a.upperBound..<source.endIndex) else { return "" }
    return String(source[a.lowerBound..<b.lowerBound])
}
let definitionPicker = pickerSource(in: definitions, label: "Definition File")
let searchAdapterPicker = pickerSource(in: native, label: "Search Adapter")
let timeoutPicker = pickerSource(in: timeout, label: "Response idle timeout")

let ordinarySearch = "R29adv41ProviderWebSearchSection(instanceID: instance.id)"
let ordinarySettings = "R29adv41ProviderSettings(instanceID: instance.id)"
check("provider detail hosts Web Search section before custom User-Agent",
      sourceSlice(detail, from: ordinarySearch, to: ordinarySettings).contains(ordinarySearch)
      && sections.contains("if instance.supportsCustomUserAgent {\n                customUserAgentSection(instance)"))
check("WorkBuddy reuses network, UA, timeout and enabled settings without a native search claim",
      workBuddy.contains("let instanceID = R26Pool.instanceID(region)")
      && workBuddy.contains("ProviderNetworkRouteSection(instanceId: instanceID)")
      && workBuddy.contains("R29adv41ProviderSettings(instanceID: instanceID)")
      && workBuddy.contains("R29adv41ProviderEnabledSection(instanceID: instanceID)")
      && detail.contains("R29adv41ProviderEnabledSection(instanceID: instance.id)")
      && sections.contains("latest.isEnabled = enabled")
      && !workBuddy.contains("R29adv41ProviderWebSearchSection")
      && !workBuddy.contains("\"Advanced\"")
      && native.contains("R26Pool.region(instanceID) == nil, R25Buddy.accountID(instanceID) == nil"))
check("provider Web Search toggle and adapter picker persist per-instance choices",
      native.contains("WebSearchSettings.setProviderEnabled(value, providerId: instance.id)")
      && native.contains("WebSearchSettings.setAdapterOverride(value, providerId: instance.id)")
      && native.contains("Text(\"OpenRouter (web plugin)\").tag(\"openRouter\")")
      && native.contains("Text(\"xAI (web_search)\").tag(\"xAI\")"))
check("dynamic automatic none/available status follows effective adapter",
       native.contains("Automatic (none)") && native.contains("Automatic — available adapter: %@")
       && native.contains("WebSearchSettings.isAdapterRoutable(override: override")
       && native.contains("webSearchStatus(instance: instance, adapter: adapter")
       && native.contains("private func webSearchStatus(instance: ProviderInstance, adapter: String")
       && native.contains("get: { enabled && adapterAvailable }")
       && native.contains(".disabled(!adapterAvailable)"))
check("automatic-none guidance is scoped to this protocol, endpoint and sign-in",
       native.contains("No automatic match for this configuration.")
       && native.contains("case .openAIResponses where instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil:")
       && native.contains("direct OpenAI Responses endpoint with Codex sign-in")
       && native.contains("case .anthropic where instance.credentialType == .oauth && !WebSearchService.hasManualOAuthToken(instance: instance):")
       && native.contains("Claude subscription sign-in cannot use Anthropic web search here")
       && native.contains("an Anthropic API key or a compatible custom endpoint may change the result.")
       && native.contains("default:\n                    return AppLocalized(\"No automatic match for this configuration.")
       && native.contains("WebSearchPolicy.independentAdapters.contains(adapter)")
       && native.contains("guard instance.isEnabled else")
       && !native.contains("Claude providers do not support web search"))
check("provider section says a custom API address is checked separately from label",
       native.contains("a custom address is checked separately from the provider label.") && native.contains("compatible relay"))
check("adapter changes cannot overwrite an explicit opt-out; an unset toggle follows discovery",
      !native.contains("WebSearchSettings.providerEnabledPrefix")
      && native.components(separatedBy: "WebSearchSettings.setProviderEnabled(").count == 2
      && service.contains("automaticAdapterAvailable: defaultProviderEnabled(providerId: providerId)")
      && !native.contains("setProviderEnabled(WebSearchSettings.defaultProviderEnabled"))
check("search status appears as a footer, not as a third settings row",
      native.contains("} footer: {") && native.contains("Text(webSearchStatus(instance: instance,")
      && native.range(of: "} footer: {")!.lowerBound < native.range(of: "Text(webSearchStatus(")!.lowerBound)
check("global Agent Tools switch remains separate",
      native.contains("The Agent Tools Web Search switch is still the global tool switch.") && !native.contains("AgentToolSwitch.webSearch.set"))
check("no forced provider Web Search section identity reset",
      !native.contains(".id(webSearchRefresh)") && native.contains("let _ = webSearchRefresh"))
check("definition picker is single-select and disassociates previous definitions",
      definitions.contains("Text(AppLocalized(\"None\")).tag(\"\")")
      && definitions.contains("runtime.setAssociated(definition.id, providerId: instance.id, associated: false)")
      && definitions.contains("runtime.setAssociated(selectedId, providerId: instance.id, associated: true)")
      && definitions.contains("ProviderConfigStore.shared.syncDefinitionModels()")
      && definitions.contains("definitionRefresh.toggle()"))
check("no unbound logging rows unless diagnostic switches need turning off",
      definitions.contains("if associated != nil || runtime.isLogging(providerId: instance.id) || runtime.isTracing(providerId: instance.id)")
      && definitions.contains("else if definitions.isEmpty"))
check("provider detail no longer adds a definition-manager action",
       !detail.contains("Manage Definition Files")
       && !detail.contains("showDefinitionManager")
       && detail.contains("providerDefinitionSection(instance)"))
check("definition section retains the native row and settings footer layout",
       definitions.contains("Picker(selection: Binding(")
       && definitions.contains("Text(AppLocalized(\"Definition File\")).foregroundStyle(.primary)")
       && definitions.contains("Choose a definition file to link it to this provider."))
check("response idle timeout covers Chat Completions and Responses but excludes direct Codex OAuth",
       detail.contains(ordinarySettings)
       && sections.contains("if (instance.providerType == .openAI || instance.providerType == .openAIResponses)\n                && !(instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil) {\n                responseIdleTimeoutSection(instance)"))
check("API-key Responses with a custom base URL keeps the same idle timeout setting",
       sections.contains("instance.providerType == .openAIResponses")
       && sections.contains("instance.effectiveCustomBaseURL == nil"))
check("response idle timeout reads and writes the existing per-instance setting",
       timeout.contains("ResponseIdleTimeoutSetting.seconds(forInstanceId: instance.id)")
       && timeout.contains("ResponseIdleTimeoutSetting.set(picked, forInstanceId: instance.id)"))
check("definition and search adapter selected values stay secondary without disabling pickers",
       !definitionPicker.isEmpty
       && definitionPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && definitionPicker.contains("Text(AppLocalized(\"Definition File\")).foregroundStyle(.primary)")
       && !definitionPicker.contains(".disabled(")
       && !searchAdapterPicker.isEmpty
       && searchAdapterPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && searchAdapterPicker.contains("Text(AppLocalized(\"Search Adapter\")).foregroundStyle(.primary)")
       && !searchAdapterPicker.contains(".disabled("))
check("response idle timeout keeps native group header and secondary value tint",
       timeoutPicker.contains("Text(AppLocalized(\"Response idle timeout\")).foregroundStyle(.primary)")
       && timeoutPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && !timeoutPicker.contains(".disabled(")
       && timeout.contains("} header: {\n            Text(AppLocalized(\"Response idle timeout\"))"))
let manager = readIOS("Views/Providers/ProviderDefinitionViews.swift")
let availability = service.components(separatedBy: "enum WebSearchService {").first ?? ""
check("detail readiness and native requests share the full endpoint mismatch policy",
      availability.contains("guard WebSearchPolicy.nativeAdapters.contains(adapter),\n              WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter,")
      && availability.contains("providerType: instance.providerType.rawValue")
      && availability.contains("customBase: instance.effectiveCustomBaseURL) == nil else { return false }")
      && !availability.contains("WebSearchPolicy.explicitAdapterMismatchMessage(")
      && service.components(separatedBy: "WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter").count - 1 == 2
      && service.contains("if let mismatch = WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter,")
      && service.contains("throw NativeSearchError(message: mismatch)")
      && policy.contains("if adapter == \"openRouter\" || adapter == \"xAI\" {")
      && policy.contains("return explicitAdapterMismatchMessage(adapter: adapter, providerType: providerType, customBase: customBase)")
      && policy.contains("guard nativeAdapters.contains(adapter) else { return nil }"))
check("master switch syncs model visibility, help outside switch row",
      manager.contains(".onChange(of: enabled) { _ in\n                        ProviderConfigStore.shared.syncDefinitionModels()")
      && manager.contains("} footer: {\n                Text(AppLocalized(\"When off, definition files below"))
check("definition logger and tracer controls remain wired",
      definitions.contains("runtime.isLogging(providerId: instance.id)")
      && definitions.contains("runtime.isTracing(providerId: instance.id)")
      && definitions.contains("setLogging(providerId: instance.id, logs: $0)")
      && definitions.contains("setLogging(providerId: instance.id, trace: $0)"))
check("native adapter availability excludes independent Search API adapters",
      service.contains("guard WebSearchPolicy.nativeAdapters.contains(resolved) else { return false }"))
check("per-provider explicit false gates availability and search",
      service.contains("webSearch.providerEnabled.")
      && service.contains("guard isProviderEnabled(providerId: instance.id) else { return false }")
      && service.contains("guard isAdapterUsable(override: override, instance: instance, modelId: entry.model.id) else {")
      && service.contains("if let unavailable = WebSearchSettings.candidateUnavailableReason(entry, store: store)")
      && policy.contains("explicitValue ?? automaticAdapterAvailable"))

// MARK: - Source resolution, preview isolation and effective runtime state

let systemPrompt = readIOS("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let agentLoop = readIOS("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let toolsSettings = readIOS("Views/Settings/ToolsSettingsView.swift")
let persistence = readIOS("Agent/Chat/AIChatViewModel+Persistence.swift")
let searchBody = sourceSlice(service,
    from: "static func search(argsJson: String, currentEntryId: String? = nil,",
    to: "// MARK: - Native (provider-hosted) search")
let availabilityKeyBody = sourceSlice(service,
    from: "static func availabilityKey(currentEntryId: String?, store: ProviderConfigStore = .shared) -> String",
    to: "static var anyNativeAdapterAvailable: Bool")
let resolveSourceBody = sourceSlice(service,
    from: "static func resolveSourceAvailability(currentEntryId: String?, store: ProviderConfigStore = .shared) -> SourceAvailability",
    to: "static func resolvePreviewAvailability(")

check("source resolution returns typed availability with source, entries, reason and preview flag",
      availability.contains("struct SourceAvailability {")
      && availability.contains("let sourceName: String")
      && availability.contains("let entries: [ModelEntry]")
      && availability.contains("let reason: String")
      && availability.contains("let isPreview: Bool")
      && availability.contains("var isAvailable: Bool { !entries.isEmpty }"))
check("follow uses only the current chat model; explicit source uses only the selected group",
      !resolveSourceBody.isEmpty
      && resolveSourceBody.contains("if source == \"follow\" {")
      && resolveSourceBody.contains("guard let currentEntryId, let entry = store.entry(for: currentEntryId) else {")
      && resolveSourceBody.contains("entries: reason == nil ? [entry] : [],")
      && resolveSourceBody.contains("guard let group = store.config.modelGroups.first(where: { $0.id == source }) else {")
      && resolveSourceBody.contains("let candidates = group.memberEntryIds.compactMap { store.entry(for: $0) }")
      && !resolveSourceBody.contains("defaultPrimaryGroupId"))
check("runtime search consumes resolved source entries and never the settings preview",
      !searchBody.isEmpty
      && searchBody.contains("let selected = WebSearchSettings.resolveSourceAvailability(currentEntryId: currentEntryId)")
      && searchBody.contains("let candidates = selected.entries")
      && searchBody.contains("guard !candidates.isEmpty else {")
      && searchBody.contains("return Result(output: \"Error: \\(selected.reason)\", success: false)")
      && !searchBody.contains("resolvePreviewAvailability"))
check("runtime availability and prompt status share the same source resolution",
      availability.contains("static func isAvailable(currentEntryId: String?) -> Bool {\n        resolveSourceAvailability(currentEntryId: currentEntryId).isAvailable\n    }")
      && systemPrompt.contains("func webSearchStatusFragment(currentEntryId: String?)")
      && systemPrompt.contains("AgentToolSwitch.webSearch.isEnabled && WebSearchSettings.isAvailable(currentEntryId: currentEntryId)"))
check("settings preview is async, preview-only and resolves through the shared new-chat default",
      availability.contains("@MainActor static func resolvePreviewAvailability(store: ProviderConfigStore = .shared) async -> SourceAvailability")
      && availability.contains("let follows = source == \"follow\"")
      && availability.contains("let entry = follows && AgentToolSwitch.webSearch.isEnabled")
      && availability.contains("? await AIChatViewModel.defaultEntryPreview(store: store)?.entry : nil")
      && availability.contains("let status = resolveSourceAvailability(currentEntryId: entry?.id, store: store)")
      && availability.contains("isPreview: source == \"follow\")")
      && persistence.contains("static func defaultEntryPreview(store: ProviderConfigStore) async -> (entry: ModelEntry, limit: Int?)?")
      && persistence.contains("guard let resolved = await defaultEntryPreview(store: store) else { return nil }")
      && persistence.contains("return .init(name: model.displayName, native: model.contextWindowTokens, groupLimit: resolved.limit)")
      && persistence.contains("if let id = store.defaultPrimaryGroupId, let group = store.group(for: id),")
      && persistence.contains("return (entry, group.contextLimitTokens)")
      && persistence.contains("let recent = await resolveLastUsedEntry(excludingSessionId: \"\", store: store)")
      && persistence.contains("guard !Task.isCancelled, let entry = recent ?? resolveLatestProviderTextEntry(store: store) else { return nil }")
      && persistence.contains("return (entry, nil)"))
check("settings preview refresh is scheduled asynchronously with stale-result guard and onDismiss resync",
      toolsSettings.contains("@State private var webSearchRefreshID: UInt = 0")
      && toolsSettings.contains("private func refreshWebSearchSourceStatus() {\n        let store = ProviderConfigStore.shared\n        webSearchGroups = store.config.modelGroups\n        webSearchRefreshID &+= 1\n    }")
      && toolsSettings.contains(".task(id: webSearchRefreshID) { await loadWebSearchPreview() }")
      && toolsSettings.contains(".onChange(of: webSearchSourceRaw) { _ in refreshWebSearchSourceStatus() }")
      && toolsSettings.contains(".onChange(of: webSearchEnabled) { _ in refreshWebSearchSourceStatus() }")
      && toolsSettings.contains(".sheet(isPresented: $showWebSearchSettings, onDismiss: refreshWebSearchSourceStatus)")
      && toolsSettings.contains("let status = await WebSearchSettings.resolvePreviewAvailability(store: store)")
      && toolsSettings.contains("guard !Task.isCancelled else { return }")
      && toolsSettings.contains("webSearchEffectiveLabel = status.isPreview")
      && toolsSettings.contains("String(format: AppLocalized(\"New chat default preview: %@\"), value)")
      && toolsSettings.contains("AppLocalized(\"Currently unavailable\")")
      && !toolsSettings.contains("let status = WebSearchSettings.resolvePreviewAvailability(store: store)"))
check("adapter override writes through the revisioned settings API from the sheet",
      toolsSettings.contains("WebSearchSettings.setAdapterOverride(newValue, providerId: instance.id)")
      && !toolsSettings.contains("UserDefaults.standard.set(newValue, forKey: WebSearchSettings.overridePrefix + instance.id)")
      && service.contains("@MainActor static func setAdapterOverride(_ value: String, providerId: String) {")
      && service.contains("explicitProviderEnabled(providerId: providerId) == nil,")
      && service.contains("setProviderEnabled(true, providerId: providerId)\n        }\n        UserDefaults.standard.set(value, forKey: overridePrefix + providerId)\n        availabilityRevision &+= 1\n    }"))
check("native adapter label is exposed by policy and reused by the settings preview",
      policy.contains("static func nativeAdapterLabel(_ adapter: String) -> String")
      && !policy.contains("private static func nativeAdapterLabel(")
      && toolsSettings.contains("backend = WebSearchPolicy.nativeAdapterLabel(adapter)"))
check("Tools Search Source picker stays snapshot-driven; dynamic help lives in the footer",
      toolsSettings.contains("Picker(AppLocalized(\"Search Source\"), selection: $webSearchSourceRaw) {")
      && toolsSettings.contains("Text(AppLocalized(\"Follow Current Model\")).tag(\"follow\")")
      && toolsSettings.contains("ForEach(webSearchGroups) { group in Text(group.name).tag(group.id) }")
      && toolsSettings.contains("Text(AppLocalized(\"Currently effective\"))")
      && toolsSettings.contains("Label(AppLocalized(\"Search API Settings\"), systemImage: CompatSymbol.resolve(\"key.fill\"))")
      && toolsSettings.contains("} footer: {\n                VStack(alignment: .leading, spacing: 4) {\n                    Text(AppLocalized(\"An explicitly selected model group tries available members in configured order until one succeeds; a failed attempt may incur another charge. Follow Current Model uses only the current model's adapter.\"))\n                    if !webSearchSourceReady && webSearchEnabled {\n                        Text(webSearchSourceReason).foregroundColor(.orange)\n                    }\n                }\n            }")
      && !toolsSettings.contains("Text(AppLocalized(\"Availability follows the current chat model's search adapter and provider settings.\"))"))
check("effective availability key covers entry/source/switch/revisions/provider settings",
      !availabilityKeyBody.isEmpty
      && availabilityKeyBody.contains("let candidateIds: [String]")
      && availabilityKeyBody.contains("if source == \"follow\" {")
      && availabilityKeyBody.contains("candidateIds = currentEntryId.flatMap { store.entry(for: $0) }.map { [$0.providerInstanceId] } ?? []")
      && availabilityKeyBody.contains("store.config.modelGroups.first(where: { $0.id == source })")
      && availabilityKeyBody.contains("AgentToolSwitch.webSearch.isEnabled ? \"global-on\" : \"global-off\"")
      && availabilityKeyBody.contains("String(store.configRevision), String(store.authRevision), String(availabilityRevision)")
      && availabilityKeyBody.contains("UserDefaults.standard.string(forKey: providerKey) ?? \"tavily\"")
      && availabilityKeyBody.contains("return \"\\(id)=\\(override),\\(enabled)\""))
check("availability key is cheap: no adapter resolution or Keychain read",
      !availabilityKeyBody.contains("resolvedAdapter")
      && !availabilityKeyBody.contains("ProviderKeychainHelper")
      && !availabilityKeyBody.contains("hasManualOAuthToken"))
check("credential and adapter settings invalidate the availability revision",
      service.components(separatedBy: "availabilityRevision &+= 1").count - 1 == 3)
check("system prompt exposes the shared availability key",
      systemPrompt.contains("@MainActor func webSearchAvailabilityKey(currentEntryId: String?) -> String {\n        WebSearchSettings.availabilityKey(currentEntryId: currentEntryId)\n    }"))
check("agent loop caches availability by key and refreshes the effective status before dispatch",
      agentLoop.contains("var activeWebSearchStatus = webSearchStatusFragment(currentEntryId: activeEntryId)")
      && agentLoop.contains("var webSearchKey = webSearchAvailabilityKey(currentEntryId: activeEntryId)")
      && agentLoop.contains("let currentWebSearchKey = helperConfig == nil\n                ? webSearchAvailabilityKey(currentEntryId: activeEntryId)\n                : webSearchKey")
      && agentLoop.contains("let webSearchChanged = helperConfig == nil && webSearchKey != currentWebSearchKey")
      && agentLoop.contains("if memoryChanged || webSearchChanged {")
      && agentLoop.contains("webSearchKey = currentWebSearchKey")
      && agentLoop.contains("activeWebSearchStatus = webSearchStatusFragment(currentEntryId: activeEntryId)")
      && agentLoop.contains("} else if userSystemPrompt.hasSuffix(priorWebSearchStatus) {")
      && agentLoop.contains("userSystemPrompt.removeLast(priorWebSearchStatus.count)")
      && agentLoop.contains("userSystemPrompt += activeWebSearchStatus")
      && agentLoop.contains("if !tools.isEmpty { tools = makeAgentTools(searchEntryId: activeEntryId) }")
      && agentLoop.contains("contextFixedTokens = ContextSizeMeter.estimateFixedTokens(systemPrompt: userSystemPrompt, tools: tools)"))
check("agent loop fallback switch refreshes cached status/key and rebuilds tools on the active entry",
      agentLoop.components(separatedBy: "webSearchStatusFragment(currentEntryId: activeEntryId)").count - 1 == 3
      && agentLoop.components(separatedBy: "webSearchAvailabilityKey(currentEntryId: activeEntryId)").count - 1 == 3
      && !agentLoop.contains("webSearchStatusFragment(currentEntryId: resolveCurrentEntry()?.id)")
      && agentLoop.contains("userSystemPrompt += memoryStatusFragment\n                activeWebSearchStatus = webSearchStatusFragment(currentEntryId: activeEntryId)\n                userSystemPrompt += activeWebSearchStatus\n                webSearchKey = webSearchAvailabilityKey(currentEntryId: activeEntryId)\n                if helperConfig == nil && !tools.isEmpty { tools = makeAgentTools(searchEntryId: activeEntryId) }"))

let batch = readIOS("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let schemas = readIOS("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
let routes = readIOS("Agent/Chat/AIChatViewModel+Fallback.swift")
// Foreground and promoted shell commands now share one Task. Verify the
// argument at each actual send, not the total number of matching substrings.
func usesServedSnapshot(_ source: String) -> Bool {
    let calls = source.components(separatedBy: "executeSingleToolUse(").dropFirst()
    guard calls.count == 2, calls.allSatisfy({ call in
        call.prefix(while: { $0 != ")" }).contains("searchEntryId: searchEntrySnapshot,")
    }) else { return false }
    let shell = sourceSlice(source, from: "let toolTask = await MainActor.run {", to: "return (idx, outcome)")
    return shell.contains("let task = Task { @MainActor in")
        && shell.contains("await self.executeSingleToolUse(")
        && shell.contains("return task")
        && shell.contains("self.moveToolToBackground(toolTask,")
        && shell.contains("return await toolTask.value")
        && source.contains("let outcome = await self.executeSingleToolUse(")
}
check("tool schema and every execution path use the served entry snapshot",
      schemas.contains("WebSearchSettings.isAvailable(currentEntryId: searchEntryId)")
      && agentLoop.contains("let searchEntrySnapshot = activeEntryId")
      && usesServedSnapshot(agentLoop)
      && batch.contains("WebSearchService.search(argsJson: argsJson, currentEntryId: searchEntryId,"))
check("a stale search entry or an independent background task fails the snapshot contract",
      !usesServedSnapshot(agentLoop.replacingOccurrences(of: "searchEntryId: searchEntrySnapshot,", with: "searchEntryId: activeEntryId,"))
      && !usesServedSnapshot(agentLoop.replacingOccurrences(of: "self.moveToolToBackground(toolTask,", with: "self.moveToolToBackground(otherTask,")))
check("empty responses advance the provider and never re-enable an empty tool list",
      routes.contains("attemptProvider = await makeAgentProvider(for: next)")
      && routes.contains("guard !tools.isEmpty else { return (prompt, []) }")
      && routes.contains("pendingModelSwitch, let entry = resolveCurrentEntry(), entry.id != checkedEntryId"))
if failures > 0 { exit(1) }
print("R197ProviderWebSearchTests passed")
