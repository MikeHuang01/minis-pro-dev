import SwiftUI
import AVFoundation

private let pickerLog = AppLogger(category: "UnifiedPicker")

// MARK: - Virtual System Voice Entries

extension ModelEntry {
    /// System ASR — Online (server-based / cloud). Higher accuracy + more languages,
    /// but needs network, caps at 1 min / request and 1000 requests/hour per device,
    /// and uploads audio to Apple. `system-asr` (no suffix) kept as the legacy /
    /// default id so old selections still resolve.
    static let systemASROnline = ModelEntry(
        uuid: "system-asr-online",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-online",
            displayName: AppLocalized("System Recognition (Online)", comment: "Built-in cloud ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// System ASR — Offline (on-device). Fully offline, no time/rate limits, audio
    /// stays on device, and the recognition-language switch actually matters
    /// (on-device is monolingual per locale). Falls back to Online when the chosen
    /// language has no on-device model.
    static let systemASROffline = ModelEntry(
        uuid: "system-asr-offline",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr-offline",
            displayName: AppLocalized("System Recognition (Offline)", comment: "Built-in on-device ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    /// Legacy/default ASR entry (maps to Offline-preferred behavior). Retained so
    /// existing "…/system-asr" references and the bare sentinel keep resolving.
    static let systemASR = ModelEntry(
        uuid: "system-asr",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-asr",
            displayName: AppLocalized("System Speech Recognition", comment: "Built-in ASR option"),
            provider: "system",
            modalityOverride: [.audioInput]
        ),
        isHidden: true
    )
    static let systemTTS = ModelEntry(
        uuid: "system-tts",
        providerInstanceId: SystemVoiceProvider.builtinProviderId,
        model: LLMModel(
            id: "system-tts",
            displayName: AppLocalized("System Voice (Auto)", comment: "Built-in TTS auto-by-language option"),
            provider: "system",
            modalityOverride: [.audioOutput]
        ),
        isHidden: true
    )

    /// One selectable ModelEntry per filtered Apple TTS voice (Stage 1). The
    /// entry id is the composite "<sentinel>/<voice.identifier>" so selection is
    /// preserved through VoiceSelectionStore and resolved back to a concrete
    /// AVSpeechSynthesisVoice at synthesis time. The always-present "System Voice
    /// (Auto)" default (`.systemTTS`) leads the list for by-language auto-select.
    @MainActor
    static func systemTTSVoiceEntries() -> [ModelEntry] {
        // providerInstanceId = the bare sentinel keeps isSystemEntry(...) true;
        // model.id = the voice identifier makes ModelEntry.id (= "{provider}/{model.id}")
        // the composite "<sentinel>/<voice.identifier>" the resolver reads back.
        SystemVoiceCatalog.ttsModels().map { model in
            ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: model,
                isHidden: true
            )
        }
    }
}

// MARK: - ModelPickerConfig

struct ModelPickerConfig {
    var title: LocalizedStringKey = "Select Model"
    var mode: Mode = .single
    var purpose: Purpose = .standard

    var explicitPreferModality: [ModelModality]?

    var groupScope: GroupScope = .all
    var conversationGroupsOnly = false

    var candidateFilter: ((ModelEntry) -> Bool)?
    var isDisabled: ((ModelEntry) -> Bool)?
    var existingIds: (@MainActor () -> Set<String>)?
    var headerNote: String?
    var showGroups: Bool = true
    var showCreateGroup: Bool = false
    var createGroupDirection: VoiceDirection?
    var dismissOnSelect: Bool = true
    var showsCurrentModelLocator: Bool = false

    var currentEntryId: (@MainActor () -> String?)?
    var currentGroupId: (@MainActor () -> String?)?

    var onSelect: (@MainActor (ModelEntry) -> Void)?
    var onSelectGroup: (@MainActor (ModelGroup) -> Void)?
    /// Tap on a member row inside an expanded group. Receives the parent group so
    /// the caller can keep the group binding (pin the entry within the group's
    /// strategy) instead of downgrading to a direct-entry binding. Falls back to
    /// `onSelect` when nil.
    var onSelectInGroup: (@MainActor (ModelEntry, ModelGroup) -> Void)?
    var onAddMulti: (@MainActor (Set<String>) -> Void)?

    /// Keep the caller in charge of confirmation / async session creation.
    @MainActor
    func chooseEntry(_ entry: ModelEntry, inGroup group: ModelGroup? = nil,
                     toggle: (String) -> Void, dismiss: () -> Void) {
        guard isDisabled?(entry) != true else { return }
        if let group, let onSelectInGroup {
            onSelectInGroup(entry, group)
        } else if mode == .multi {
            toggle(entry.id)
            return
        } else {
            onSelect?(entry)
        }
        if dismissOnSelect { dismiss() }
    }

    enum Mode { case single, multi }
    enum Purpose { case standard, compaction }
    enum GroupScope {
        case all
        case single(String?)
        case none
    }

    @MainActor
    var effectivePreferModality: [ModelModality]? {
        if let explicit = explicitPreferModality { return explicit }
        guard case .single(let groupId) = groupScope, let gid = groupId else { return nil }
        let store = ProviderConfigStore.shared
        if gid == store.voiceInputGroupId  { return [.audioInput] }
        if gid == store.voiceOutputGroupId { return [.audioOutput] }
        // [T-ios-vision-group #182] Adding models to the Vision Group surfaces
        // image-capable models first — a text-only member there would be dead
        // weight the resolver silently filters out.
        if gid == store.visionGroupId      { return [.imageInput] }
        return nil
    }

    // MARK: - Factory Methods

    /// Whether `model` can serve the voice direction: dedicated voice model OR
    /// multimodal with the required audio modality (chat-based transcription).
    /// A catalog-tagged OpenRouter model is judged by its voice role
    /// ([T-openrouter-voice-catalog]); everything else keeps the audio-bit rule.
    private static func canServe(_ model: LLMModel, direction: VoiceDirection) -> Bool {
        direction == .input ? model.isVoiceInputCandidate : model.isVoiceOutputCandidate
    }

    @MainActor
    static func voiceInput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Input",
            mode: .single,
            explicitPreferModality: [.audioInput],
            groupScope: .single(store.voiceInputGroupId),
            isDisabled: { !canServe($0.model, direction: .input) },
            showCreateGroup: true,
            createGroupDirection: .input,
            // Effective selection mirrors VoiceProviderResolver: explicit override
            // first; with no override the configured group is the selection; with
            // neither, the offline System engine is the effective default.
            currentEntryId: {
                if let sel = selection.inputEntryId { return sel }
                return store.voiceInputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.inputEntryId == nil ? store.voiceInputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // Preserve the Online/Offline composite id (entry.id =
                    // "<sentinel>/system-asr-online|offline") so the choice survives;
                    // the bare/legacy System entry collapses to the sentinel.
                    let eid = entry.id
                    selection.inputEntryId = (eid.hasSuffix("/system-asr-online")
                        || eid.hasSuffix("/system-asr-offline")) ? eid : VoiceProviderResolver.systemEntryId
                } else {
                    selection.inputEntryId = entry.id
                }
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .input) }) ?? entries.first {
                    selection.inputEntryId = e.id
                }
            }
        )
    }

    @MainActor
    static func voiceOutput() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        let selection = VoiceSelectionStore.shared
        return ModelPickerConfig(
            title: "Voice Output",
            mode: .single,
            explicitPreferModality: [.audioOutput],
            groupScope: .single(store.voiceOutputGroupId),
            isDisabled: { !canServe($0.model, direction: .output) },
            showCreateGroup: true,
            createGroupDirection: .output,
            currentEntryId: {
                if let sel = selection.outputEntryId { return sel }
                return store.voiceOutputGroupId == nil ? VoiceProviderResolver.systemEntryId : nil
            },
            currentGroupId: {
                selection.outputEntryId == nil ? store.voiceOutputGroupId : nil
            },
            onSelect: { entry in
                if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                    // A specific System voice (composite id "<sentinel>/<voiceId>")
                    // is preserved so synthesis uses that exact AVSpeechSynthesisVoice;
                    // the bare "System Voice (auto)" default collapses to the sentinel.
                    selection.outputEntryId = VoiceProviderResolver.selectedSystemVoiceId(entry.id) != nil
                        ? entry.id
                        : VoiceProviderResolver.systemEntryId
                } else {
                    selection.outputEntryId = entry.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            },
            onSelectGroup: { group in
                let entries = group.memberEntryIds.compactMap { store.entry(for: $0) }
                if let e = entries.first(where: { canServe($0.model, direction: .output) }) ?? entries.first {
                    selection.outputEntryId = e.id
                }
                VoiceOutputPlayer.shared.resetActiveModel()
            }
        )
    }

    @MainActor
    static func agentLoopAddModels() -> ModelPickerConfig {
        let store = ProviderConfigStore.shared
        return ModelPickerConfig(
            mode: .multi,
            groupScope: .none,
            existingIds: {
                let entries = Set(store.agentLoopModelEntryIds)
                let groupEntryIds = Set(store.agentLoopGroupIds.compactMap { store.group(for: $0) }.flatMap(\.memberEntryIds))
                return entries.union(groupEntryIds)
            },
            onAddMulti: { ids in for id in ids.sorted() { store.addAgentLoopEntry(id) } }
        )
    }
}

/// The checked group, not whichever provider happens to serve it, is the
/// session's selection. Direct entries use the provider-qualified row ID.
enum ModelPickerLocation: Hashable {
    case group(String), entry(String)

    static func resolve(group: String?, entry: String?, hasGroup: (String) -> Bool,
                        hasEntry: (String) -> Bool) -> Self? {
        if let group { return hasGroup(group) ? .group(group) : nil }
        guard let entry, hasEntry(entry) else { return nil }
        return .entry(entry)
    }
}

private extension ModelEntry {
    // Group members can have the same String ID as a provider's direct row.
    var pickerLocation: ModelPickerLocation { .entry(id) }
}

private struct ModelLocatorButton: View {
    @Environment(\.dismissSearch) private var dismissSearch
    @Environment(\.isSearching) private var isSearching
    let locate: () -> Void

    var body: some View {
        Button {
            if isSearching { dismissSearch() }
            locate()
        } label: {
            Image(systemName: "scope")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(AppLocalized("Show current model")))
        .accessibilityIdentifier("picker.showCurrentModel")
        .padding(16)
    }
}

// MARK: - UnifiedModelPicker

struct UnifiedModelPicker: View {
    let config: ModelPickerConfig
    @ObservedObject private var store = ProviderConfigStore.shared
    @ObservedObject private var buddyDirectory = R28RegionRefresh.shared
    /// Observed so the System voice rows rebuild when the available-voices roster
    /// changes (Enhanced/Premium pack download, Personal Voice creation).
    @ObservedObject private var systemVoiceRoster = SystemVoiceRoster.shared
    @Environment(\.presentationMode) private var presentationMode

    @State private var searchText = ""
    /// [T-picker-search-debounce] The query the LIST actually filters on (GH#271).
    ///
    /// `searchText` follows the keyboard; this trails it by `searchDebounce`.
    /// Binding the filter straight to `searchText` meant every keystroke ran the
    /// whole filter+sort pass synchronously during view evaluation — at 7,000+
    /// models that is a visible freeze per character. Debouncing collapses a
    /// burst of typing into ONE pass.
    @State private var debouncedSearch = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var selectedEntryIds: Set<String> = []
    @State private var expandedGroupIds: Set<String> = []
    @State private var collapsedInstanceIds: Set<String> = []
    @State private var visibleSelection: ModelPickerLocation?
    @State private var pendingLocation: ModelPickerLocation?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapseSeeded = false
    @State private var showCreateGroupSheet = false
    /// Presents the full Model Groups management page (Settings → Model Groups)
    /// on top of the picker via the "Edit" affordance in the group section header,
    /// so users can reconfigure groups without dismissing the picker and digging
    /// through Settings.
    @State private var showGroupsManager = false
    /// The model row whose Quick Test sheet is open (nil = none). Set by the
    /// per-row bolt button so any model — cloud, group member, or System voice —
    /// can be smoke-tested (speak / text output) without leaving the picker.
    @State private var quickTestEntry: ModelEntry?
    /// [T-picker-provider-edit] The provider whose detail page is open from its
    /// section header's edit button (nil = none).
    @State private var editingProvider: ProviderEditTarget?
    /// [T-quota-badge-ui] The provider whose quota detail sheet is open from its
    /// header pill. Hosted here like `editingProvider`, not on the header.
    @State private var quotaDetailProvider: ProviderEditTarget?

    /// [T-picker-provider-edit] Identifiable wrapper so `.sheet(item:)` can drive
    /// the provider detail page.
    struct ProviderEditTarget: Identifiable, Equatable { let id: String }

    /// [T-picker-provider-edit] The instance a section header's edit button may
    /// open, or nil when there is none: only a provider saved in the store has a
    /// detail page. The built-in System voice section is a synthetic, local-only
    /// instance (never stored) - `instance(for:)` resolves it, but there is
    /// nothing to edit, so it is excluded explicitly as well as by the lookup.
    static func providerEditTarget(forSectionInstanceId id: String,
                                   storedInstanceIds: [String]) -> ProviderEditTarget? {
        guard !id.isEmpty,
              id != SystemVoiceProvider.builtinProviderId,
              !id.hasPrefix(SystemVoiceProvider.builtinProviderId + "/"),
              storedInstanceIds.contains(id) else { return nil }
        return ProviderEditTarget(id: id)
    }

    // [T-picker-cache-first] The rows this render draws, and where they came
    // from. `nil` means "nothing computed yet" — only then does the list show a
    // spinner. A warm cache renders on the FIRST frame, so the sheet is never
    // waiting on the model list.
    @State private var sections: [InstanceSection]?
    /// The `configRevision` the current `sections` were built from, so a refresh
    /// that produces identical input can skip re-publishing (and re-rendering).
    @State private var sectionsRevision: UInt?
    @State private var refreshTask: Task<Void, Never>?

    typealias InstanceSection = (instance: ProviderInstance, entries: [ModelEntry])

    /// Process-wide, keyed by the picker's identity (its config) + the store
    /// revision. Reopening the same picker while nothing changed is a cache hit,
    /// which is the common case: the user taps the model button repeatedly.
    @MainActor
    private enum SectionCache {
        static var revision: UInt?
        static var byKey: [String: [InstanceSection]] = [:]

        static func read(key: String, revision current: UInt) -> [InstanceSection]? {
            guard revision == current else { return nil }
            return byKey[key]
        }

        static func write(key: String, revision current: UInt, value: [InstanceSection]) {
            // A revision bump invalidates every key at once — entries computed
            // from older config must never be served.
            if revision != current { byKey.removeAll(); revision = current }
            byKey[key] = value
        }
    }

    /// Distinguishes the pickers that share this view (session picker, group
    /// builder, agent-loop add, voice pickers): each filters the pool
    /// differently, so they cannot share a cache slot.
    private var cacheKey: String {
        let prefs = (config.effectivePreferModality ?? []).map { String(describing: $0) }.sorted().joined(separator: ",")
        let existing = config.existingIds?().sorted().joined(separator: ",") ?? ""
        let hasFilter = config.candidateFilter != nil ? "f" : "-"
        let authKey = isCompaction ? store.authRevision : 0
        return "\(config.title)|\(config.mode)|\(config.purpose)|\(prefs)|\(hasFilter)|\(existing.hashValue)|\(systemVoiceRoster.revision)|\(authKey)"
    }

    private var isMulti: Bool { config.mode == .multi }
    private var isCompaction: Bool { config.purpose == .compaction }

    // ModelGroupDetailView uses this configuration for "Add Models".
    private var showsRegionalSubscriptions: Bool {
        guard isMulti, !config.showGroups, case .single(.some(_)) = config.groupScope else { return false }
        return true
    }

    // MARK: - Candidate Filtering

    private func matchesPreference(_ modality: ModelModality, prefs: [ModelModality]) -> Bool {
        prefs.contains { modality.isSuperset(of: $0) }
    }

    private var candidateEntries: [ModelEntry] {
        let prefs = config.effectivePreferModality
        var pool = store.modelEntries.filter { entry in
            guard !entry.isHidden else { return false }
            if let region = R26Pool.region(entry.providerInstanceId), R26Pool.members(region).isEmpty { return false }
            guard store.instance(for: entry.providerInstanceId)?.isEnabled == true else { return false }
            guard let prefs, !prefs.isEmpty else { return true }
            return matchesPreference(entry.model.capabilities.supportedModalities, prefs: prefs)
        }
        if let prefs, !prefs.isEmpty {
            if prefs.contains(where: { $0 == .audioInput }) {
                // Two selectable System ASR models: Online (cloud) leads — higher
                // accuracy + more languages — then Offline (on-device) for
                // privacy/offline. The user picks the trade-off explicitly.
                pool.append(.systemASROnline)
                pool.append(.systemASROffline)
            }
            if prefs.contains(where: { $0 == .audioOutput }) {
                // "System Voice (Auto)" default first, then one row per installed
                // Apple voice (Stage 1). `systemVoiceRoster` is observed so the
                // list rebuilds when the user downloads/removes voice packs.
                pool.append(.systemTTS)
                pool.append(contentsOf: ModelEntry.systemTTSVoiceEntries())
            }
        }
        if let f = config.candidateFilter { pool = pool.filter(f) }
        if let existing = config.existingIds?() { pool = pool.filter { !existing.contains($0.id) } }
        return pool
    }

    private var systemEntries: [ModelEntry] {
        candidateEntries.filter { VoiceProviderResolver.isSystemEntry($0.providerInstanceId) }
    }

    private var regularEntries: [ModelEntry] {
        candidateEntries.filter { !VoiceProviderResolver.isSystemEntry($0.providerInstanceId) }
    }

    /// [T-picker-cache-first] The expensive build (whole-table sort + per-entry
    /// instance lookup + per-section sort). Called ONLY from `loadSections`,
    /// never from `body` — it used to be a computed property that `body` hit
    /// several times per render, re-sorting all ~1100 entries each time.
    private func buildSections() -> [InstanceSection] {
        var result: [(ProviderInstance, [ModelEntry])] = []
        // Built-in System engine FIRST — as its own provider section (Phase C), the
        // same collapsible header treatment as any cloud provider, driven by the
        // synthetic local-only instance rather than a parallel systemSection.
        if !systemEntries.isEmpty {
            result.append((SystemVoiceProvider.providerInstance, systemEntries))
        }
        let grouped = Dictionary(grouping: regularEntries, by: { $0.providerInstanceId })
        var seen = Set<String>()
        // [T-ios-model-picker-provider-order] Walk providerType-major, exactly
        // like ProviderInstancesView's section list, then `store.instances`
        // order WITHIN each type.
        //
        // Both screens already read the same `store.instances` array in the
        // same order — the bug was never a different sort key. The management
        // page renders `ForEach(ProviderType.allCases) { type in
        // store.instances.filter { $0.providerType == type } }`, i.e. it is
        // grouped by protocol ("OpenAI", "Responses API (v3)", …), so the
        // global array's type-interleaving is invisible there. This picker
        // walked the same array FLAT, which exposed that interleaving and made
        // the two orders disagree (user report: management shows
        // RelayA → RelayA-Image → RelayA-Grok …, picker shows DeepSeek → RelayA → Codex CPA
        // → RelayA-Image …).
        //
        // Reordering cannot fix this from the data side: `moveInstances`
        // deliberately permutes only WITHIN a type section and pins every other
        // instance to its existing global slot, so an OpenAI provider can never
        // be dragged past a Responses-API one. Type-major iteration here is
        // what makes the picker reproduce what the user actually arranged.
        for type in ProviderType.allCases {
            for instance in store.instances
            where instance.isEnabled && instance.providerType == type {
                guard !seen.contains(instance.id) else { continue }
                seen.insert(instance.id)
                if let entries = grouped[instance.id], !entries.isEmpty {
                    // [T-model-release-ranking] Order models WITHIN the section
                    // newest-first. This is a different axis from the provider
                    // ordering above and must not be confused with it: provider
                    // sections follow the user's arrangement, models inside a
                    // section follow release date.
                    //
                    // `candidateEntries` comes from `store.modelEntries`, whose
                    // getter applies `sortedEntries` — instance cluster, then
                    // `baseModel.id` ALPHABETICALLY. It does NOT apply
                    // `releaseRankOrder`, so this picker was showing models
                    // alphabetically and silently losing the release ranking
                    // that `visibleEntries(for:)` gives the provider-detail
                    // list. That matters most in the COLLAPSED state, where the
                    // section renders `entries.prefix(1)`: the one model on
                    // screen was the alphabetically-first, which is exactly the
                    // "first entry is a stale/dead model" hazard
                    // T-model-release-ranking exists to prevent (OpenMinis#83 —
                    // the unusable model's 400 renders as an empty reply and
                    // reads as "the app is broken").
                    var seenEntries = Set<String>()
                    let distinct = isCompaction ? entries.filter { seenEntries.insert($0.id).inserted } : entries
                    result.append((instance, ProviderConfigStore.sortedByReleaseRank(distinct)))
                }
            }
        }
        return result
    }

    // MARK: - Search

    /// [T-picker-search-debounce] How long typing must settle before the list
    /// re-filters. 120ms sits inside the 100-150ms the issue suggests: long
    /// enough that a burst of typing is one pass, short enough to feel
    /// immediate.
    /// Seconds; `Duration` is iOS 16, so the debounce is a plain Double and
    /// feeds `Task.compat14Sleep(seconds:)`.
    private static let searchDebounce: Double = 0.120

    /// [T-picker-search-cap] Rows rendered for one search.
    ///
    /// A two-letter query against an aggregator can match thousands of models,
    /// and mounting that many rows at once stalls the main thread no matter how
    /// fast the filter is. The cap bounds the WORK, and the footer says the
    /// result was truncated so it never silently looks like "that's all".
    private static let maxSearchResults = 150

    /// Match + rank in one pass. 0 = no match.
    ///
    /// [T-picker-search-relevance] Replaces the old Bool `fuzzyMatch` (GH#272):
    /// filtering alone left results in the provider's default order, so a loose
    /// subsequence hit could outrank an exact one.
    private func matchScore(_ text: String, query: String) -> Int {
        ModelSearchScorer.score(text, query: query)
    }

    /// [T-picker-cache-first] Search filtering runs over the CACHED sections, not
    /// over the raw store: it is a cheap substring pass on an already-built list,
    /// and keeping it out of the cache means typing never rebuilds the pool.
    private var filteredEntriesByInstance: [InstanceSection] {
        let base = sections ?? []
        // [T-picker-search-debounce] Filter on the DEBOUNCED query, not on
        // `searchText` — that is what keeps a keystroke from triggering this
        // whole pass during view evaluation.
        let query = debouncedSearch.lowercased()
        guard !query.isEmpty else { return base }
        return base.compactMap { item in
            // [T-picker-search-provider-name] A provider-name hit shows the
            // instance's WHOLE model list, mirroring visibleGroups where a
            // group-name hit shows the whole group. Self-hosted instances are
            // the case that made this gap visible: their label is the only
            // memorable name ("host.example.com"), while the model ids underneath
            // are opaque gguf paths that share no substring with it — so
            // searching the provider name found nothing at all.
            if matchScore(item.instance.label, query: query) > 0 { return item }
            if showsRegionalSubscriptions, let region = R26Pool.region(item.instance.id),
               matchesSubscriptionRegion(region, query: query) { return item }
            // [T-picker-search-relevance] Score once per entry, then sort by it
            // (GH#272). Ties fall back to `releaseRankOrder`, which is the order
            // the list already uses when nothing is being searched — so equal
            // relevance keeps the familiar newest/most-capable-first ordering.
            let scored: [(entry: ModelEntry, score: Int)] = item.entries.compactMap { entry in
                let s = ModelSearchScorer.bestScore(
                    of: [entry.model.displayName, entry.model.id], query: query)
                return s > 0 ? (entry, s) : nil
            }
            guard !scored.isEmpty else { return nil }
            let ranked = scored.sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                return ProviderConfigStore.releaseRankOrder(a.entry, b.entry)
            }.map(\.entry)
            return (item.instance, ranked)
        }
    }

    /// [T-picker-search-cap] `filteredEntriesByInstance`, truncated to
    /// `maxSearchResults` rows in total (GH#271).
    ///
    /// Applied ACROSS sections rather than per section: a single aggregator
    /// instance holding 7,000 models is the reported case, and a per-section cap
    /// would not bound it at all. Sections are consumed in their existing order,
    /// and because entries inside each one are already relevance-sorted, what
    /// survives truncation is the most relevant part rather than an arbitrary
    /// slice.
    private var cappedEntriesByInstance: [InstanceSection] {
        let all = filteredEntriesByInstance
        guard !debouncedSearch.isEmpty else { return all }
        var remaining = Self.maxSearchResults
        var out: [InstanceSection] = []
        for section in all {
            if remaining <= 0 { break }
            if section.entries.count <= remaining {
                out.append(section)
                remaining -= section.entries.count
            } else {
                out.append((section.instance, Array(section.entries.prefix(remaining))))
                remaining = 0
            }
        }
        return out
    }

    /// Total matches before the cap — drives the "showing N of M" footer.
    private var totalSearchMatches: Int {
        filteredEntriesByInstance.reduce(0) { $0 + $1.entries.count }
    }

    // MARK: - Groups

    private var visibleGroups: [ModelGroup] {
        switch config.groupScope {
        case .all:
            let groups = config.conversationGroupsOnly ? store.conversationModelGroups : store.modelGroups
            let query = debouncedSearch.lowercased()
            guard !query.isEmpty else { return groups }
            return groups.filter { matchScore($0.name, query: query) > 0 }
        case .single(let groupId):
            guard let gid = groupId, let g = store.group(for: gid) else { return [] }
            let query = debouncedSearch.lowercased()
            guard !query.isEmpty else { return [g] }
            if matchScore(g.name, query: query) > 0 { return [g] }
            let memberMatch = g.memberEntryIds.contains { id in
                store.entry(for: id).map { matchScore($0.model.displayName, query: query) > 0 } ?? false
            }
            return memberMatch ? [g] : []
        case .none:
            return []
        }
    }

    // MARK: - Body

    /// Resolve against the unfiltered, already-built sections. Never run a
    /// second search or sort here, and do not offer a jump to a removed row.
    private var currentLocation: ModelPickerLocation? {
        guard config.showsCurrentModelLocator, !isMulti else { return nil }
        return ModelPickerLocation.resolve(group: config.currentGroupId?(), entry: config.currentEntryId?(),
            hasGroup: { id in config.showGroups && (config.conversationGroupsOnly ? store.conversationModelGroups : store.modelGroups).contains { $0.id == id } },
            hasEntry: { id in
                sections?.contains { section in
                    id.hasPrefix(section.instance.id + "/") && section.entries.contains { $0.id == id }
                } == true
            })
    }

    // Only the checked row tracks its lifecycle, not every model in a large
    // catalog. A folded provider already renders its selected entry first.
    @ViewBuilder private func selectionMarker(_ location: ModelPickerLocation, selected: Bool) -> some View {
        if config.showsCurrentModelLocator && selected && !isMulti {
            Color.clear.allowsHitTesting(false)
                .onAppear { visibleSelection = location }
                .onDisappear { if visibleSelection == location { visibleSelection = nil } }
        }
    }

    @ViewBuilder private var locatableList: some View {
        if config.showsCurrentModelLocator && !isMulti {
            ScrollViewReader { proxy in
                pickerList
                    .overlay(alignment: .bottomTrailing) {
                        if let target = currentLocation, target != visibleSelection {
                            ModelLocatorButton {
                                searchDebounceTask?.cancel()
                                searchText = ""
                                debouncedSearch = ""
                                pendingLocation = target
                            }
                        }
                    }
                    // Wait for the cleared search to restore the uncapped rows.
                    .onChange(of: pendingLocation) { request in
                        guard let request else { return }
                        pendingLocation = nil
                        guard request == currentLocation, searchText.isEmpty, debouncedSearch.isEmpty else { return }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            proxy.scrollTo(request, anchor: .center)
                        }
                    }
            }
        } else {
            pickerList
        }
    }

    private func subscriptionTitle(_ region: R25Region) -> String {
        "WorkBuddy · " + (region == .cn
            ? R20UIStrings.text("国内版", "China")
            : R20UIStrings.text("国际版", "Global"))
    }

    private func matchesSubscriptionRegion(_ region: R25Region, query: String) -> Bool {
        query.isEmpty || matchScore(subscriptionTitle(region), query: query) > 0
            || matchScore(R20UIStrings.text("订阅", "Subscriptions"), query: query) > 0
    }

    private var pickerList: some View {
        let items = cappedEntriesByInstance
        let regionalItems = showsRegionalSubscriptions
            ? items.filter { R26Pool.region($0.instance.id) != nil } : []
        let regions = showsRegionalSubscriptions ? R25Region.allCases.filter { region in
            matchesSubscriptionRegion(region, query: debouncedSearch.lowercased())
                || regionalItems.contains { $0.instance.id == R26Pool.instanceID(region) }
        } : []
        return List {
            if let note = config.headerNote {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: CompatSymbol.resolve("info.circle"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(note)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            // System now renders through the generic instanceSection loop below
            // (its synthetic instance leads entriesByInstance) — no parallel section.

            if config.showGroups && (!visibleGroups.isEmpty || (isCompaction && searchText.isEmpty)) {
                Section {
                    if visibleGroups.isEmpty {
                        Text(R20UIStrings.text("没有模型组", "No model groups"))
                            .foregroundColor(.secondary)
                    }
                    ForEach(visibleGroups) { group in
                        groupRow(group)
                            .id(ModelPickerLocation.group(group.id))
                        if expandedGroupIds.contains(group.id) {
                            groupMemberRows(group)
                        }
                    }
                } header: {
                    HStack {
                        Text(AppLocalized("Model Groups"))
                        Spacer()
                        Button {
                            showGroupsManager = true
                        } label: {
                            Text(AppLocalized("Edit"))
                                .font(.caption)
                                .textCase(nil)
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.accentColor)
                    }
                } footer: {
                    if searchText.isEmpty, !isCompaction {
                        switch config.groupScope {
                        case .all:
                            Text(AppLocalized("Bind this session to a group for automatic fallback or load balancing."))
                        case .single:
                            Text(AppLocalized("Pick a group whose audio-capable models drive this direction."))
                        case .none:
                            EmptyView()
                        }
                    }
                }
            }

            // [T-picker-search-cap] Render the capped list; the footer below
            // says so when matches were truncated.
            ForEach(regions, id: \.self) { region in
                regionalSubscriptionSection(region, entries: regionalItems.first {
                    $0.instance.id == R26Pool.instanceID(region)
                }?.entries ?? [])
            }
            ForEach(items, id: \.instance.id) { item in
                if !showsRegionalSubscriptions || R26Pool.region(item.instance.id) == nil {
                    instanceSection(item)
                }
            }
            if !debouncedSearch.isEmpty, totalSearchMatches > Self.maxSearchResults {
                Section {
                    // Format string, not interpolation into the key: an
                    // interpolated key would bake runtime numbers into the
                    // catalog lookup and never resolve.
                    Text(String(format: AppLocalized("Showing the %d best matches of %d. Type more to narrow the search."),
                                Self.maxSearchResults, totalSearchMatches))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }

            // [T-picker-cache-first] Cold path only: no cache yet, first build
            // still running. A warm open never shows this.
            if sections == nil {
                Section {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            ProgressView()
                            Text(AppLocalized("Loading models..."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
            } else if visibleGroups.isEmpty && items.isEmpty && regions.isEmpty {
                emptySection
            }

            if config.showCreateGroup {
                Section {
                    Button {
                        showCreateGroupSheet = true
                    } label: {
                        Label(LKey("Create group from models…"), systemImage: CompatSymbol.resolve("plus.rectangle.on.folder"))
                            .font(.subheadline)
                    }
                    .buttonStyle(SettingsNavigationButtonStyle())
                    .listRowInsets(EdgeInsets())
                }
            }
        }
    }

    var body: some View {
        locatableList
        .compatSearchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models")
        // [T-picker-search-debounce] Drive the debounced query (GH#271).
        //
        // Each keystroke cancels the pending task, so a burst of typing runs the
        // filter+sort ONCE instead of once per character. Clearing is applied
        // immediately — waiting 120ms to restore the full list after the user
        // empties the field reads as lag, and restoring it costs nothing since
        // the unsearched path just returns the cached sections.
        .onChange(of: searchText) { newValue in
            searchDebounceTask?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                debouncedSearch = ""
                return
            }
            searchDebounceTask = Task { @MainActor in
                try? await Task.compat14Sleep(seconds: Self.searchDebounce)
                guard !Task.isCancelled else { return }
                debouncedSearch = trimmed
            }
        }
        .onDisappear { searchDebounceTask?.cancel() }
        .navigationTitle(config.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // [T-picker-cache-first] Cache read is synchronous, so a warm open
            // already has its rows on this first frame; the rebuild is deferred.
            loadSections()
            seedCollapse()
            SystemVoiceCatalog.startObservingVoiceChanges()
        }
        .onDisappear { refreshTask?.cancel() }
        .onChange(of: sections == nil) { _ in seedCollapse() }
        .onChange(of: store.configRevision) { _ in loadSections() }
        .onChange(of: store.authRevision) { _ in
            guard isCompaction else { return }
            sectionsRevision = nil
            loadSections()
        }
        .onChange(of: systemVoiceRoster.revision) { _ in
            sectionsRevision = nil
            loadSections()
        }
        .toolbar { toolbarContent }
        .sheet(isPresented: $showCreateGroupSheet) {
            CompatNavigationStack {
                UnifiedModelPicker(config: createGroupConfig())
            }
            .settingsNavigationResponse()
        }
        .sheet(isPresented: $showGroupsManager) {
            CompatNavigationStack {
                ModelGroupsView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLocalized("Done")) { showGroupsManager = false }
                        }
                    }
            }
        }
        .sheet(item: $editingProvider) { target in
            // [T-picker-provider-edit] The provider's own detail page, on top of
            // the picker (same pattern as the Model Groups "Edit" sheet), so the
            // user returns to the picker with their place kept. Edits land in the
            // store and the picker rebuilds from `configRevision`.
            CompatNavigationStack {
                Group {
                    if let region = R26Pool.region(target.id) {
                        R25AccountsView(region: region)
                    } else {
                        ProviderInstanceDetailView(instanceId: target.id)
                    }
                }
                    .toolbar {
                        // Leading: the detail page's own action owns the trailing slot.
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { editingProvider = nil }
                        }
                    }
            }
        }
        .sheet(item: $quotaDetailProvider) { target in
            // [T-quota-badge-ui] Read-only quota details, on top of the picker.
            QuotaDetailSheet(instanceId: target.id)
                .compatDetents([.medium, .large])
                .compatDragIndicator(.visible)
        }
        .sheet(item: $quickTestEntry) { entry in
            // [T-quicktest-stale-session] .id(entry.id) forces a FRESH view
            // identity per model: @StateObject's initial-value closure only
            // evaluates when the identity is first established, and an
            // interactive swipe-dismiss followed by opening another model's
            // test could reuse the previous identity — header showed the new
            // model while TestSession still ran the OLD one.
            ModelQuickTestSheet(entry: entry)
                .id(entry.id)
                .compatDetents([.medium, .large])
                .compatDragIndicator(.visible)
        }
    }

    /// Green "Active" capsule for the model a group is currently using. Sits
    /// inline after the model name rather than at the row's trailing edge,
    /// where it took width from the "Provider · model-id" line and made long
    /// ids wrap. `fixedSize` keeps the capsule whole, so a long name wraps
    /// beside it exactly as it did before rather than squeezing it.
    private var activeBadge: some View {
        Text("Active")
            .font(.caption2.weight(.medium))
            .foregroundColor(.green)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.green.opacity(0.1))
            .clipShape(Capsule())
            .fixedSize()
    }

    /// [T-opt-decouple] "This model runs the optimisation logic" marker on the
    /// current row. Same symbol as the Settings › Agent Tools row
    /// (`ToolsSettingsView`), so the two places read as one feature. Resolved
    /// through the per-model → global chain: a model explicitly set to
    /// "App Default" (or one outside DeepSeek/Claude that inherits a global
    /// "App Default") shows no badge.
    private var optimizationBadge: some View {
        Image(systemName: CompatSymbol.resolve("bolt.badge.automatic"))
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(.accentColor)
            .fixedSize()
            .accessibilityLabel(Text("Optimization Logic enabled"))
    }

    /// Compact per-row Quick Test button — opens the SAME ModelQuickTestSheet used
    /// by the provider model list, for a consistent experience everywhere (the
    /// sheet auto-plays audio results, so a voice test speaks on its own). Reused
    /// across cloud rows, group members, and System voices.
    private func quickTestButton(_ entry: ModelEntry) -> some View {
        Button {
            quickTestEntry = entry
        } label: {
            Image(systemName: CompatSymbol.resolve("bolt.badge.checkmark"))
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("picker.quickTest.\(entry.id)")
        .accessibilityLabel(Text("Quick Test \(entry.model.displayName)"))
    }

    /// Nested multi-select picker for "Create group from models…". The voice
    /// direction is carried via `explicitPreferModality` (no group exists yet,
    /// so scope inference can't apply) — the System virtual entry unlocks
    /// automatically for the matching direction.
    @MainActor
    private func createGroupConfig() -> ModelPickerConfig {
        let dir = config.createGroupDirection
        let parentConfig = config
        let dismissPicker: () -> Void = { presentationMode.wrappedValue.dismiss() }
        return ModelPickerConfig(
            title: "Create Group",
            mode: .multi,
            explicitPreferModality: dir.map { $0 == .input ? [.audioInput] : [.audioOutput] },
            groupScope: .none,
            headerNote: dir?.filterNote,
            onAddMulti: { ids in
                guard !ids.isEmpty else { return }
                let store = ProviderConfigStore.shared
                let name = Self.uniqueGroupName(for: dir, store: store)
                let group = ModelGroup(name: name, memberEntryIds: ids.sorted())
                store.addGroup(group)
                if let dir {
                    if dir == .input { store.voiceInputGroupId = group.id }
                    else { store.voiceOutputGroupId = group.id }
                }
                if let firstId = ids.sorted().first {
                    if let entry = store.entry(for: firstId) {
                        parentConfig.onSelect?(entry)
                    } else if VoiceProviderResolver.isSystemEntry(firstId) {
                        parentConfig.onSelect?(dir == .output ? .systemTTS : .systemASR)
                    }
                }
                dismissPicker()
            }
        )
    }

    private static func uniqueGroupName(for dir: VoiceDirection?, store: ProviderConfigStore) -> String {
        let base: String
        switch dir {
        case .input:  base = AppLocalized("Voice Input", comment: "Default voice input group name")
        case .output: base = AppLocalized("Voice Output", comment: "Default voice output group name")
        case nil:     base = AppLocalized("New Group", comment: "Default group name")
        }
        let existing = Set(store.modelGroups.map(\.name))
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: - Toolbar

    private var addableSelectedEntryIds: Set<String> {
        guard showsRegionalSubscriptions else { return selectedEntryIds }
        let existing = config.existingIds?() ?? []
        let prefs = config.effectivePreferModality ?? []
        // The user can switch a regional model off in the detail sheet while
        // its selection is still held by this picker. Read the current store,
        // not the cached list or the active search results.
        return selectedEntryIds.filter { id in
            guard let instanceId = id.split(separator: "/", maxSplits: 1).first.map(String.init),
                  R26Pool.region(instanceId) != nil else { return true }
            guard !existing.contains(id), let entry = store.entry(for: id), !entry.isHidden, !entry.isUnavailableFromProvider,
                  store.instance(for: instanceId)?.isEnabled == true,
                  config.candidateFilter?(entry) != false, config.isDisabled?(entry) != true else { return false }
            return prefs.isEmpty || matchesPreference(entry.model.capabilities.supportedModalities, prefs: prefs)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // [ios14] `ToolbarContentBuilder` only gained `if`/`else` in iOS 16;
        // below it the condition moves inside each item's own ViewBuilder.
        ToolbarItemGroup(placement: .compatTopBarLeading) {
            if isMulti {
                Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
            }
        }
        ToolbarItemGroup(placement: .compatTopBarTrailing) {
            if isMulti {
                let count = addableSelectedEntryIds.count
                Button("Add (\(count))") {
                    let ids = addableSelectedEntryIds
                    guard !ids.isEmpty else { return }
                    config.onAddMulti?(ids)
                    presentationMode.wrappedValue.dismiss()
                }
                .font(.body.weight(.semibold))
                .disabled(count == 0)
            } else {
                Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
            }
        }
    }

    /// A stable "which System row" key from an entry/selection id: the specific
    /// voice id, the ASR online/offline variant, or "" for the bare sentinel / auto
    /// default. Lets exactly ONE System row show selected in the generic entryRow.
    private static func systemRowKey(_ id: String?) -> String {
        guard let id else { return "" }
        if let v = VoiceProviderResolver.selectedSystemVoiceId(id) { return v }
        if id.hasSuffix("/system-asr-online")  { return "asr-online" }
        if id.hasSuffix("/system-asr-offline") { return "asr-offline" }
        return ""   // bare sentinel / auto default
    }

    // MARK: - Group Row

    // A zero-distance drag for highlight can win over the tap on iOS 16.
    // Use native button press/cancellation instead. Explicit styles also keep
    // List from forwarding a single tap to all buttons in the row.
    // The native button reports pressure; the surrounding HStack paints it.
    // This includes arbitrary quota/quick-test widths without changing their
    // hit targets or nesting those controls inside the selection button.
    private struct SelectionPressed: PreferenceKey {
        static var defaultValue: Bool { false }
        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }

    private struct SelectionRowFill: ViewModifier {
        @Environment(\.colorScheme) private var scheme

        func body(content: Content) -> some View {
            content.backgroundPreferenceValue(SelectionPressed.self) { pressed in
                (pressed ? PressFeedback.rowFill(scheme) : Color.clear)
                    .allowsHitTesting(false)
            }
        }
    }

    private struct SelectionStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
                .preference(key: SelectionPressed.self, value: configuration.isPressed)
        }
    }

    @ViewBuilder
    private func groupRow(_ group: ModelGroup) -> some View {
        let isSelected = isGroupSelected(group)

        HStack(spacing: 0) {
            Button {
                config.onSelectGroup?(group)
                dismissIfNeeded()
            } label: {
                groupLabel(group, isSelected: isSelected)
            }
            .buttonStyle(SelectionStyle())
            .accessibilityIdentifier("picker.group.\(group.id)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .contextMenu {
                Button {
                    UIPasteboard.general.string = "group:\(group.id)"
                    MinisToast.show(AppLocalized("Copied: \(group.name)"))
                } label: {
                    Label(LKey("Copy Shortcut Model ID"), systemImage: CompatSymbol.resolve("link"))
                }
            }
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedGroupIds.contains(group.id) {
                        _ = expandedGroupIds.remove(group.id)
                    } else {
                        expandedGroupIds.insert(group.id)
                    }
                }
            } label: {
                Image(systemName: CompatSymbol.resolve(expandedGroupIds.contains(group.id) ? "chevron.up" : "chevron.down"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color(UIColor.tertiarySystemFill))
                    .clipShape(Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("picker.expand.\(group.id)")
            .padding(.trailing, 8)
        }
        .background { selectionMarker(.group(group.id), selected: isSelected) }
        .modifier(SelectionRowFill())
        .listRowInsets(EdgeInsets())
    }

    private func groupLabel(_ group: ModelGroup, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve(isSelected ? "checkmark.circle.fill" : "circle"))
                .font(.system(size: 20))
                .foregroundColor(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))
            Image(systemName: CompatSymbol.resolve("square.stack.3d.up.fill"))
                .font(.caption).foregroundColor(.blue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(Color(UIColor.label))
                    strategyBadge(group.strategy)
                }
                groupSubtitle(group)
            }

            Spacer()

            if !isCompaction, case .all = config.groupScope,
               store.defaultPrimaryGroupId == group.id {
                // [T-default-badge-short] Own key, not the shared "Default":
                // the capsule needs the shortest idiomatic form ("Predet.",
                // "По умолч."), while the settings rows reusing "Default" keep
                // the full word. One line, never squeezed: a long translation
                // narrows the group name beside it instead of wrapping here.
                Text("Default (badge)", comment: "Short tag on the default model group in the model picker; keep it as short as possible")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.blue)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(Capsule())
                    .fixedSize()
            }
        }
    }

    private func isGroupSelected(_ group: ModelGroup) -> Bool {
        config.currentGroupId?() == group.id
    }

    @ViewBuilder
    private func groupSubtitle(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text(AppLocalized("No models"))
                .font(.caption)
                .foregroundColor(Color(UIColor.tertiaryLabel))
        } else if isGroupSelected(group),
                  let eid = config.currentEntryId?(),
                  let entry = store.entry(for: eid) {
            Text("→ \(entry.model.displayName)")
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            let available = availableMemberEntryIds(group).count
            let total = group.memberEntryIds.count
            if available == total {
                Text(AppLocalized("\(total) models"))
                    .font(.caption)
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            } else if available == 0 {
                Text(AppLocalized("\(total) models · all unavailable"))
                    .font(.caption)
                    .foregroundColor(.red.opacity(0.7))
            } else {
                Text(AppLocalized("\(available)/\(total) available"))
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        }
    }

    private func strategyBadge(_ strategy: RoutingStrategy) -> some View {
        HStack(spacing: 2) {
            Image(systemName: CompatSymbol.resolve(strategy == .fallback ? "arrow.down.circle" : "arrow.triangle.branch"))
                .font(.system(size: 8))
            Text(strategy == .fallback ? "FB" : "LB")
                .font(.system(size: 9, weight: .medium, design: .rounded))
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Color(UIColor.quaternarySystemFill))
        .clipShape(Capsule())
    }

    private func availableMemberEntryIds(_ group: ModelGroup) -> [String] {
        group.memberEntryIds.filter { memberUnavailableReason($0) == nil }
    }

    private func memberUnavailableReason(_ entryId: String) -> String? {
        // Resolve the entry — real store entry, or a virtual built-in (System)
        // entry. A model that needs no credential (offline built-in) is always
        // available, so it short-circuits BEFORE the instance/credential checks.
        // This is property-driven: no "is this System?" branch here.
        guard let entry = store.entry(for: entryId) ?? Self.systemEntry(for: entryId) else {
            return AppLocalized("Model not found")
        }
        if !entry.displayTraits.requiresCredential { return nil }
        if entry.isHidden { return AppLocalized("Hidden") }
        // [T-model-absence-grace] The provider has stopped listing this model.
        // The entry is retained (with its overrides) through the grace window,
        // but routing must not pick it in the meantime — a request would go to a
        // model the endpoint no longer serves. Reported like "Hidden" so group
        // fallback skips it and the row explains itself, rather than the entry
        // disappearing and taking the user's settings with it.
        if entry.isUnavailableFromProvider { return AppLocalized("Not listed by provider") }
        guard let instance = store.instance(for: entry.providerInstanceId) else {
            return AppLocalized("Provider not found")
        }
        if !instance.isEnabled { return AppLocalized("Provider disabled") }
        if isCompaction, R26Pool.region(instance.id) != nil { return nil }
        if !instance.hasAnyCredential { return AppLocalized("Not signed in") }
        return nil
    }

    /// Maps an entry id that refers to the built-in System engine to the matching
    /// virtual entry, nil for regular ids. Order matters:
    ///   1. A SPECIFIC voice id ("…/com.apple.voice.…") → a real per-voice entry
    ///      carrying that voice's localized display name (so a group lists e.g.
    ///      "Samantha (English, Female voice)", NOT the generic "System Voice").
    ///   2. The TTS auto default ("…/output" / "…/system-tts") → .systemTTS.
    ///   3. The ASR Online/Offline variants ("…/system-asr-online|offline").
    ///   4. Everything else (bare sentinel, "…/system-asr", "…/input") → .systemASR.
    @MainActor
    static func systemEntry(for id: String) -> ModelEntry? {
        guard VoiceProviderResolver.isSystemEntry(id) else { return nil }
        if let voiceId = VoiceProviderResolver.selectedSystemVoiceId(id) {
            // The voice IS a TTS voice member. If it's currently installed, use its
            // rich localized name; if NOT installed on this device (e.g. a synced
            // group picked a voice this device doesn't have), still render it as a
            // TTS entry with a name derived from the identifier — never fall through
            // to the generic ASR row (which showed the wrong "System Speech
            // Recognition" + mic icon for uninstalled voices).
            let name: String
            if let voice = AVSpeechSynthesisVoice(identifier: voiceId) {
                name = SystemVoiceCatalog.displayName(for: voice)
            } else {
                // Not installed on this device (e.g. a synced group named a voice
                // this device lacks). Derive "Tingting (zh-CN) · not installed" from
                // the identifier "com.apple.voice.super-compact.zh-CN.Tingting".
                let parts = voiceId.split(separator: ".").map(String.init)
                let leaf = parts.last ?? voiceId
                let lang = parts.count >= 2 ? parts[parts.count - 2] : ""
                let notInstalled = AppLocalized("not installed", comment: "voice pack not downloaded")
                name = lang.isEmpty ? "\(leaf) · \(notInstalled)" : "\(leaf) (\(lang)) · \(notInstalled)"
            }
            return ModelEntry(
                providerInstanceId: SystemVoiceProvider.builtinProviderId,
                model: LLMModel(
                    id: voiceId,
                    displayName: name,
                    provider: SystemVoiceProvider.builtinProviderId,
                    modalityOverride: [.audioOutput]),
                isHidden: true)
        }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/system-asr-online") { return .systemASROnline }
        if id.hasSuffix("/system-asr-offline") { return .systemASROffline }
        return .systemASR
    }

    /// Instance variant that resolves a bare sentinel by the picker's own
    /// modality preference (TTS context → System Voice).
    private func systemVirtualEntry(forMemberId id: String) -> ModelEntry {
        // A specific voice id → its real per-voice entry (localized voice name).
        if VoiceProviderResolver.selectedSystemVoiceId(id) != nil,
           let e = Self.systemEntry(for: id) { return e }
        if id.hasSuffix("/output") || id.hasSuffix("/system-tts") { return .systemTTS }
        if id.hasSuffix("/input") || id.hasSuffix("/system-asr") { return .systemASR }
        // Bare sentinel — pick by the picker's modality preference.
        if config.effectivePreferModality?.contains(where: { $0 == .audioOutput }) == true {
            return .systemTTS
        }
        return .systemASR
    }

    @ViewBuilder
    private func groupMemberRows(_ group: ModelGroup) -> some View {
        if group.memberEntryIds.isEmpty {
            Text(AppLocalized("No models in this group"))
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.leading, 30)
                .padding(.vertical, 4)
        } else {
            ForEach(group.memberEntryIds, id: \.self) { entryId in
                // System member ids never resolve via store.entry — in a voice
                // context (audio preference active) render the virtual System
                // entry (selectable) instead of "Model not found". In non-voice
                // contexts (e.g. the session picker listing a voice group) fall
                // through to the unavailable row so System can't be bound as a
                // chat model.
                if VoiceProviderResolver.isSystemEntry(entryId), config.effectivePreferModality != nil {
                    expandedEntryRow(systemVirtualEntry(forMemberId: entryId), parentGroup: group)
                } else if let reason = memberUnavailableReason(entryId) {
                    unavailableMemberRow(entryId: entryId, reason: reason, group: group)
                        .padding(.leading, 30)
                } else if let entry = store.entry(for: entryId) {
                    expandedEntryRow(entry, parentGroup: group)
                }
            }
        }
    }

    @ViewBuilder
    private func expandedEntryRow(_ entry: ModelEntry, parentGroup: ModelGroup) -> some View {
        let isSystem = VoiceProviderResolver.isSystemEntry(entry.providerInstanceId)
        let isActive = (config.currentGroupId?() == parentGroup.id && config.currentEntryId?() == entry.id)
            || (isSystem && VoiceProviderResolver.isSystemEntry(config.currentEntryId?()))
        let disabled = config.isDisabled?(entry) ?? false

        HStack(spacing: 0) {
            selectionButton(entry, group: parentGroup, selected: isActive, disabled: disabled) {
                memberLabel(entry, isActive: isActive, disabled: disabled)
            }
            .padding(.leading, 30)
            // The quota pill is itself a Button. Keep it outside the selection
            // label so checking quota never also changes the active model.
            if isCompaction {
                ModelQuotaHintView(instanceId: entry.providerInstanceId, modelId: entry.baseModel.id)
                    .padding(.trailing, 10)
            } else {
                if !isSystem { memberQuota(entry) }
                quickTestButton(entry)
                    .padding(.trailing, 10)
            }
        }
        .modifier(SelectionRowFill())
        .listRowInsets(EdgeInsets())
    }

    private func memberLabel(_ entry: ModelEntry, isActive: Bool, disabled: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve(isActive ? "checkmark.circle.fill" : "circle"))
                .font(.system(size: 17))
                .foregroundColor(isActive ? Color.accentColor : Color(UIColor.quaternaryLabel))

            providerDot(entry.model.provider)
                .opacity(disabled ? 0.4 : 1)

            VStack(alignment: .leading, spacing: 1) {
                // [T-model-row-premature-wrap] Name + tags on ONE line whenever
                // they fit; otherwise the name keeps the full width and the tags
                // move to their own line. A plain HStack instead wrapped the NAME
                // to make room for the fixed-size tags ("Claude / Sonnet 5 [pill]
                // [Active]"), and a wrapped text is only as wide as its longest
                // line, which left the unused space on the right.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .quotaCapCenter, spacing: 4) {
                        memberRowName(entry, disabled: disabled)
                            .fixedSize(horizontal: true, vertical: false)
                        memberRowTags(isActive: isActive, disabled: disabled)
                    }
                    stackedMemberRow(entry, isActive: isActive, disabled: disabled)
                }
                R32BuddyBadgePills(badges: buddyBadges(for: entry))
                HStack(spacing: 4) {
                    if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                        Text(instanceLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.secondary)
                        Text(AppLocalized("·"))
                            .font(.caption2)
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    Text(entry.model.id)
                        .font(.caption2)
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
            // [T-model-row-premature-wrap] The column takes the free width
            // itself. A bare Spacer() here cost its minimum length plus one
            // more 10 pt stack gap even with nothing to push apart, which
            // wrapped the name and the provider · id line early.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Model name on a group member row.
    private func memberRowName(_ entry: ModelEntry, disabled: Bool) -> some View {
        Text(entry.model.displayName)
            .font(.subheadline)
            .foregroundColor(disabled ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
            .alignmentGuide(.quotaCapCenter) { $0.quotaCapCenter }
    }

    /// [ios14] Stacked member row: name on its own line, tags underneath. The
    /// iOS 14 stand-in for the `ViewThatFits` single-line variant.
    private func stackedMemberRow(_ entry: ModelEntry, isActive: Bool, disabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            memberRowName(entry, disabled: disabled)
            HStack(alignment: .center, spacing: 4) {
                memberRowTags(isActive: isActive, disabled: disabled)
            }
        }
    }

    private func memberQuota(_ entry: ModelEntry) -> some View {
        ModelQuotaMemberPill(instanceId: entry.providerInstanceId,
                             modelId: entry.baseModel.id) {
            quotaDetailProvider = ProviderEditTarget(id: entry.providerInstanceId)
        }
    }

    @ViewBuilder
    private func memberRowTags(isActive: Bool, disabled: Bool) -> some View {
        if isActive {
            activeBadge
        }
        if disabled {
            Text("unavailable", comment: "Modality-incompatible model tag")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.orange)
        }
    }

    /// [T-ios-picker-prune-dangling-member] True when this member refers to an
    /// entry that no longer exists at all — the "Model not found" case, where
    /// the row can only render the bare id because there is nothing to resolve.
    ///
    /// Deliberately narrower than "unavailable". The other reasons
    /// (Hidden / Provider disabled / Not signed in / Provider not found) all
    /// describe a member whose entry is still present and whose row will come
    /// back the moment the user signs in or re-enables the provider; offering
    /// to delete those would turn a transient state into permanent config loss.
    /// Only a member with no entry behind it is safe to offer for removal.
    private func isDanglingMember(_ entryId: String) -> Bool {
        store.entry(for: entryId) == nil && Self.systemEntry(for: entryId) == nil
    }

    /// Drop one dangling member from a group.
    ///
    /// Routed through `store.updateGroup`, which diffs the prior member list
    /// against the new one and stamps `removedMembers[id] = now`. That
    /// tombstone is what makes the removal survive the inbound union-merge on
    /// other devices — mutating `memberEntryIds` in place without it would let
    /// the next sync from a peer resurrect the row.
    private func removeDanglingMember(_ entryId: String, from group: ModelGroup) {
        guard var fresh = store.group(for: group.id) else { return }
        guard fresh.memberEntryIds.contains(entryId) else { return }
        fresh.memberEntryIds.removeAll { $0 == entryId }
        store.updateGroup(fresh, orderReason: "user-delete")
        MinisToast.show(AppLocalized("Removed from group"))
    }

    @ViewBuilder
    private func unavailableMemberRow(entryId: String, reason: String, group: ModelGroup) -> some View {
        let entry = store.entry(for: entryId)
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve("circle"))
                .font(.system(size: 17))
                .foregroundColor(Color(UIColor.quaternaryLabel))

            if let entry {
                providerDot(entry.model.provider)
                    .opacity(0.4)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                    HStack(spacing: 4) {
                        if let instanceLabel = store.instance(for: entry.providerInstanceId)?.label {
                            Text(instanceLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                        }
                        Text(AppLocalized("·"))
                            .font(.caption2)
                            .foregroundColor(Color(UIColor.quaternaryLabel))
                        Text(reason)
                            .font(.caption2)
                            .foregroundColor(.red.opacity(0.7))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entryId.components(separatedBy: "/").last ?? entryId)
                        .font(.subheadline)
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                    Text(reason)
                        .font(.caption2)
                        .foregroundColor(.red.opacity(0.7))
                }
            }

            Spacer()

            // [T-ios-picker-prune-dangling-member] A one-tap prune for members
            // whose entry is gone. The loader deliberately PRESERVES unresolved
            // UUID members (a member missing from the store may just be a
            // sync gap, not a stale id), so the app cannot prune these on its
            // own — which leaves the user looking at rows of raw UUIDs with no
            // way to clear them. This button is that way.
            //
            // Only for genuinely dangling members: see `isDanglingMember`.
            if isDanglingMember(entryId) {
                Button {
                    removeDanglingMember(entryId, from: group)
                } label: {
                    Image(systemName: CompatSymbol.resolve("minus.circle.fill"))
                        .font(.system(size: 17))
                        .foregroundColor(.red.opacity(0.8))
                }
                // The row sits inside a tappable list; without this the button's
                // tap would also fall through to the row behind it.
                .buttonStyle(.borderless)
                .accessibilityLabel(LKey("Remove from group"))
            }
        }
    }

    // MARK: - Regional Subscription Sections

    private func regionalSubscriptionSection(_ region: R25Region, entries: [ModelEntry]) -> some View {
        Section {
            Button {
                editingProvider = ProviderEditTarget(id: R26Pool.instanceID(region))
            } label: {
                Label(R20UIStrings.text("管理订阅", "Manage Subscription"),
                      systemImage: CompatSymbol.resolve(region == .cn ? "person.crop.circle" : "globe"))
            }
            .accessibilityIdentifier("picker.subscription.\(region.rawValue)")

            ForEach(entries, id: \.pickerLocation) { entry in
                entryRow(entry)
            }
        } header: {
            Text(subscriptionTitle(region))
        } footer: {
            if sections != nil && entries.isEmpty && debouncedSearch.isEmpty {
                Text(R20UIStrings.text(
                    "没有可添加的模型。请在订阅详情中检查账号和已启用的模型。",
                    "No models to add. Open the subscription to check its accounts and enabled models."
                ))
            }
        }
    }

    // MARK: - Instance Section

    @ViewBuilder
    private func instanceSection(_ item: (instance: ProviderInstance, entries: [ModelEntry])) -> some View {
        let isCollapsed = searchText.isEmpty && collapsedInstanceIds.contains(item.instance.id)
        // When collapsed, surface the currently-selected entry (if it lives in
        // this section) rather than blindly the first — so the active model stays
        // visible with its checkmark even while the section is folded.
        let collapsedEntry: [ModelEntry] = {
            if !isMulti, config.currentGroupId?() == nil, let eid = config.currentEntryId?() {
                // System selection may be the bare sentinel — match by row key.
                if VoiceProviderResolver.isSystemEntry(item.instance.id),
                   let sel = item.entries.first(where: { Self.systemRowKey($0.id) == Self.systemRowKey(eid) }) {
                    return [sel]
                }
                if let selected = item.entries.first(where: { $0.id == eid }) {
                    return [selected]
                }
            }
            return Array(item.entries.prefix(1))
        }()
        let visibleEntries = isCollapsed ? collapsedEntry : item.entries
        Section {
            // Use a scoped ForEach identity, not eager .id on every row.
            ForEach(visibleEntries, id: \.pickerLocation) { entry in
                entryRow(entry)
            }
            if isCollapsed && item.entries.count > 1 {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        _ = collapsedInstanceIds.remove(item.instance.id)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("chevron.down"))
                            .font(.system(size: 11, weight: .medium))
                        Text(AppLocalized("Show \(item.entries.count) models"))
                            .font(.caption)
                    }
                    .foregroundColor(.accentColor)
                }
            }
        } header: {
            HStack(spacing: 8) {
                // [T-picker-provider-edit] A long provider name truncates rather
                // than pushing the two fixed-size buttons off the row.
                Text(item.instance.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                // [T-provider-quota P2] The account's balance / quota, the only
                // place a shared pool is shown in the picker. Empty without data.
                if isCompaction {
                    R31CompactionBalanceBadge(instanceId: item.instance.id)
                } else {
                    QuotaSectionHeaderBadge(instanceId: item.instance.id) {
                        quotaDetailProvider = ProviderEditTarget(id: item.instance.id)
                    }
                }
                Spacer(minLength: 8)
                if let target = Self.providerEditTarget(forSectionInstanceId: item.instance.id,
                                                        storedInstanceIds: store.instances.map(\.id)) {
                    // [T-picker-provider-edit] Edit sits LEFT of the chevron and is
                    // its own plain button, so a tap here never folds the section.
                    // [T-picker-provider-edit-text] Styled exactly like the Model
                    // Groups header's "Edit" link (caption text, tint, plain) so
                    // the page has one edit idiom; the spoken label still names
                    // the provider. One line and fixedSize, so a long provider
                    // name truncates instead of wrapping or hiding it.
                    Button {
                        editingProvider = target
                    } label: {
                        Text("Edit")
                            .font(.caption)
                            .textCase(nil)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                    .fixedSize()
                    .accessibilityLabel(Text("Edit \(item.instance.label)"))
                }
                if searchText.isEmpty && item.entries.count > 1 {
                    let collapsed = collapsedInstanceIds.contains(item.instance.id)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if collapsed {
                                _ = collapsedInstanceIds.remove(item.instance.id)
                            } else {
                                collapsedInstanceIds.insert(item.instance.id)
                            }
                        }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(collapsed ? "chevron.down" : "chevron.up"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color(UIColor.tertiarySystemFill))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .textCase(nil)
                }
            }
        }
    }

    // MARK: - Entry Row

    private func entryRow(_ entry: ModelEntry) -> some View {
        let disabled = config.isDisabled?(entry) ?? false
        let traits = entry.displayTraits
        let isSelected: Bool = {
            if isMulti { return selectedEntryIds.contains(entry.id) }
            guard config.currentGroupId?() == nil, let eid = config.currentEntryId?() else { return false }
            // Built-in System entries select by their row key (voice / asr-online|
            // offline / auto), since the stored selection may be the bare sentinel;
            // regular entries match by exact id.
            if VoiceProviderResolver.isSystemEntry(entry.providerInstanceId) {
                return VoiceProviderResolver.isSystemEntry(eid)
                    && Self.systemRowKey(eid) == Self.systemRowKey(entry.id)
            }
            return eid == entry.id
        }()

        return HStack(spacing: 0) {
            selectionButton(entry, group: nil, selected: isSelected, disabled: disabled) {
                entryLabel(entry, traits: traits, isSelected: isSelected, disabled: disabled)
            }
            if !isCompaction {
                quickTestButton(entry)
                    .padding(.trailing, 10)
            }
        }
        .modifier(SelectionRowFill())
        .background { selectionMarker(.entry(entry.id), selected: isSelected) }
        .opacity(disabled ? 0.6 : 1)
        .listRowInsets(EdgeInsets())
    }

    private func selectionButton<LabelContent: View>(_ entry: ModelEntry, group: ModelGroup?,
                                                     selected: Bool, disabled: Bool,
                                                     @ViewBuilder label: () -> LabelContent) -> some View {
        Button {
            config.chooseEntry(entry, inGroup: group, toggle: toggleSelection,
                               dismiss: { presentationMode.wrappedValue.dismiss() })
        } label: {
            label()
        }
        .buttonStyle(SelectionStyle())
        .disabled(disabled)
        .accessibilityIdentifier("picker.entry.\(group?.id ?? "direct").\(entry.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button {
                UIPasteboard.general.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalized("Copied: \(entry.model.displayName)"))
            } label: {
                Label(LKey("Copy Shortcut Model ID"), systemImage: CompatSymbol.resolve("link"))
            }
        }
    }

    private func entryLabel(_ entry: ModelEntry, traits: ModelDisplayTraits, isSelected: Bool, disabled: Bool) -> some View {
        HStack(spacing: 10) {
                Image(systemName: CompatSymbol.resolve(isSelected ? "checkmark.circle.fill" : "circle"))
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? Color.accentColor : Color(UIColor.tertiaryLabel))

                Image(systemName: CompatSymbol.resolve(traits.iconSymbol))
                    .font(.system(size: 11))
                    .foregroundColor(traits.tint)
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(entry.model.displayName)
                            .font(.subheadline)
                            .foregroundColor(disabled ? Color(UIColor.tertiaryLabel) : Color(UIColor.label))
                        if !isMulti, config.currentGroupId?() != nil,
                           config.currentEntryId?() == entry.id {
                            activeBadge
                        }
                        // [T-opt-decouple] The CURRENT model row: either the
                        // direct selection or the entry a group resolves to.
                        if isSelected, !isMulti, !isCompaction,
                           ModelOptimizationSettings.isOptimized(forModel: entry.model.id) {
                            optimizationBadge
                        }
                    }
                    // [T-model-row-premature-wrap] The id line has the same trap as
                    // the group rows' name line: in one HStack the fixed-width tags
                    // keep their width and the id wraps into the rest, only as wide
                    // as its longest line ("mimo-v2.6-" / "pro-ultraspeed" in 91 pt
                    // of a 245 pt column). One line when it all fits; otherwise the
                    // id keeps the full width and the tags drop below it.
                    let badges = traits.subtitle == nil ? modalityBadges(entry.model) : []
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            entryRowSubtitle(entry, traits: traits)
                                .fixedSize(horizontal: true, vertical: false)
                            if !badges.isEmpty {
                                Text("·")
                                    .font(.caption2)
                                    .foregroundColor(Color(UIColor.quaternaryLabel))
                            }
                            entryRowTags(badges, disabled: disabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            entryRowSubtitle(entry, traits: traits)
                            if !badges.isEmpty || disabled {
                                HStack(spacing: 4) {
                                    entryRowTags(badges, disabled: disabled)
                                }
                            }
                        }
                    }
                    R32BuddyBadgePills(badges: buddyBadges(for: entry))
                }
                // [T-model-row-premature-wrap] Same fix as the group rows: the
                // column takes the free width instead of a Spacer.
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Quota hint + the subtitle (built-ins) or raw model id (cloud models).
    @ViewBuilder
    private func entryRowSubtitle(_ entry: ModelEntry, traits: ModelDisplayTraits) -> some View {
        HStack(spacing: 4) {
            // [T-provider-quota P2] Only a warning on a pool bound to
            // THIS model; the shared account is on the section header.
            ModelQuotaHintView(instanceId: entry.providerInstanceId,
                               modelId: entry.baseModel.id)
            // Subtitle from traits (e.g. "iOS built-in, works offline")
            // for built-ins; the raw model id for cloud models.
            Text(traits.subtitle ?? entry.model.id)
                .font(.caption2)
                .foregroundColor(Color(UIColor.tertiaryLabel))
        }
    }

    /// Modality tags and the "unavailable" tag, as HStack children.
    @ViewBuilder
    private func entryRowTags(_ badges: [String], disabled: Bool) -> some View {
        ForEach(badges, id: \.self) { badge in
            Text(badge)
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color(UIColor.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        if disabled {
            Text("unavailable", comment: "Modality-incompatible model tag")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.orange)
        }
    }

    // MARK: - Empty State

    private var emptySection: some View {
        Section {
            VStack(spacing: 8) {
                Image(systemName: CompatSymbol.resolve(searchText.isEmpty ? "cpu" : "magnifyingglass"))
                    .font(.system(size: 28))
                    .foregroundColor(Color(UIColor.quaternaryLabel))
                Text(searchText.isEmpty ? "No models available" : "No results")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text(searchText.isEmpty
                     ? "Configure providers in Settings to see models here."
                     : "Try a different search term.")
                    .font(.caption)
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }

    // MARK: - Helpers

    private func dismissIfNeeded() {
        if config.dismissOnSelect { presentationMode.wrappedValue.dismiss() }
    }

    private func buddyBadges(for entry: ModelEntry) -> [R32BuddyBadge]? {
        guard let region = R26Pool.region(entry.providerInstanceId) else { return nil }
        return buddyDirectory.cachedBuddyBadges(modelID: entry.baseModel.id, region: region)
    }

    @ViewBuilder
    private func providerDot(_ provider: String) -> some View {
        Circle()
            .fill(providerColor(provider))
            .frame(width: 6, height: 6)
    }

    private func providerColor(_ provider: String) -> Color {
        ModelEntry.providerTint(provider)
    }

    private func modalityBadges(_ model: LLMModel) -> [String] {
        let m = model.capabilities.supportedModalities
        var badges: [String] = []
        if m.contains(.imageInput)  { badges.append("img") }
        if m.contains(.audioInput)  { badges.append("audio") }
        if m.contains(.videoInput)  { badges.append("video") }
        if m.contains(.pdfInput)    { badges.append("pdf") }
        if m.contains(.imageOutput) { badges.append("img-out") }
        if m.contains(.audioOutput) { badges.append("audio-out") }
        if m.contains(.videoOutput) { badges.append("video-out") }
        return badges
    }

    private func toggleSelection(_ entryId: String) {
        if selectedEntryIds.contains(entryId) {
            selectedEntryIds.remove(entryId)
        } else {
            selectedEntryIds.insert(entryId)
        }
    }

    // MARK: - Cache-first loading [T-picker-cache-first]

    /// Serve the cache synchronously (so the sheet's FIRST frame already has
    /// rows), then recompute off the main actor and publish only if the result
    /// actually differs. With no cache, `sections` stays nil and the list shows
    /// its loading row until the first compute lands.
    private func loadSections() {
        let revision = store.configRevision
        let key = cacheKey

        // Warm path — no spinner, no work on the presentation frame.
        if let cached = SectionCache.read(key: key, revision: revision) {
            if sections == nil { sections = cached; sectionsRevision = revision }
        }
        // Already current for this revision: nothing to recompute.
        if sectionsRevision == revision, sections != nil { return }

        refreshTask?.cancel()
        refreshTask = Task { @MainActor in
            // Yield first so the sheet's presentation animation gets its frames
            // before the rebuild runs. This is what keeps "open" feeling instant
            // even on the cold path.
            await Task.yield()
            guard !Task.isCancelled else { return }
            let rebuilt = buildSections()
            guard !Task.isCancelled else { return }
            SectionCache.write(key: key, revision: revision, value: rebuilt)
            // Skip a no-op publish so a refresh that changes nothing does not
            // re-render the list under the user.
            if sectionsRevision != revision || !sameSections(sections, rebuilt) {
                sections = rebuilt
                sectionsRevision = revision
            }
        }
    }

    private func sameSections(_ a: [InstanceSection]?, _ b: [InstanceSection]) -> Bool {
        guard let a, a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.instance.id != y.instance.id { return false }
            if x.entries.count != y.entries.count { return false }
            if !zip(x.entries, y.entries).allSatisfy({ $0.id == $1.id }) { return false }
        }
        return true
    }

    private func seedCollapse() {
        // [T-picker-cache-first] Nothing to seed from until rows exist; on the
        // cold path this is re-run once the first build publishes.
        guard !collapseSeeded, sections != nil else { return }
        collapseSeeded = true
        // Voice pickers (Voice Input / Output group binding, or an explicit audio
        // modality preference) exist specifically to browse and add TTS/ASR voices.
        // Dedicated voice providers carry many rows (Azure TTS ~39 voices, Doubao
        // 8, MiMo 9), so the default ">1 model → collapse to one row + Show N"
        // behavior hid every voice but the first behind a disclosure — users
        // reported the voices as "missing" from the Add Models list. In a voice
        // scenario, keep all sections expanded so every voice is immediately
        // visible. Non-voice pickers are unaffected.
        let prefs = config.effectivePreferModality
        let isVoiceScenario = prefs?.contains { $0 == .audioInput || $0 == .audioOutput } == true
        guard !isVoiceScenario else {
            collapsedInstanceIds = []
            return
        }
        var ids = Set<String>()
        // System is now an ordinary entry in the section list (its synthetic
        // instance), so this single loop collapses it too when it has >1 model
        // (the ~60 voice roster shouldn't fill the list).
        // [T-picker-cache-first] Seeds from whatever is loaded now; re-seeded
        // when the first async build lands (see `.onChange(of: sections)`).
        for item in (sections ?? []) where item.entries.count > 1 {
            ids.insert(item.instance.id)
        }
        collapsedInstanceIds = ids
    }
}
