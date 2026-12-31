import SwiftUI

private let pickerLog = AppLogger(category: "ModelPicker")

@MainActor
extension ProviderConfigStore {
    /// Only the two chat pickers use this projection. A shared primary/sub
    /// group remains selectable; never infer a group's role from its name.
    var conversationModelGroups: [ModelGroup] {
        let search = WebSearchSettings.source
        let vision = visionGroupId
        let primary = defaultPrimaryGroupId, sub = defaultSubGroupId
        return modelGroups.filter { group in
            if group.id == primary || group.id == sub { return true }
            if group.id == vision || (search != "follow" && group.id == search) { return false }
            // Pro has no separate image-output slot. Exclude only a dedicated
            // image group; a mixed group keeps its text-capable candidates.
            return group.memberEntryIds.isEmpty || !group.memberEntryIds.allSatisfy { id in
                guard let modality = entry(for: id)?.model.modalityOverride else { return false }
                return modality.contains(.imageOutput) && !modality.contains(.textOutput)
            }
        }
    }
}

/// In-session model picker — thin wrapper around `UnifiedModelPicker` that adds
/// session binding logic and the non-text-output confirmation alert.
struct SessionModelPicker: View {
    let sessionId: String?
    var ensureSessionId: (() async -> String)?
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.presentationMode) private var presentationMode
    @State private var pendingNonTextOutput: PendingSelection?
    @State private var bindingInFlight = false

    private struct PendingSelection: Identifiable {
        let id = UUID()
        let entry: ModelEntry
        let group: ModelGroup?
        let modalityLabel: String
        let isGroupBind: Bool
    }

    init(sessionId: String?, ensureSessionId: (() async -> String)? = nil) {
        self.sessionId = sessionId
        self.ensureSessionId = ensureSessionId
    }

    private var currentEntryId: String? {
        guard let sid = sessionId,
              let binding = store.binding(for: sid) else { return nil }
        switch binding.primarySource {
        case .directEntry(let entryId, _): return entryId
        case .group(_, let resolvedEntryId): return resolvedEntryId
        }
    }

    private var currentGroupId: String? {
        guard let sid = sessionId else { return store.defaultPrimaryGroupId }
        guard let binding = store.binding(for: sid) else {
            return store.defaultPrimaryGroupId
        }
        if case .group(let groupId, _) = binding.primarySource {
            return groupId
        }
        return nil
    }

    var body: some View {
        UnifiedModelPicker(config: .init(
            title: "Choose Model",
            mode: .single,
            groupScope: .all,
            conversationGroupsOnly: true,
            dismissOnSelect: false,
            showsCurrentModelLocator: true,
            currentEntryId: { [self] in currentEntryId },
            currentGroupId: { [self] in currentGroupId },
            onSelect: { entry in handleEntryTap(entry) },
            onSelectGroup: { group in handleGroupTap(group) },
            onSelectInGroup: { entry, group in handleEntryTap(entry, inGroup: group) }
        ))
        .compatAlert(
            AppLocalized("This model may not work as an Agent"),
            isPresented: Binding(
                get: { pendingNonTextOutput != nil },
                set: { if !$0 { pendingNonTextOutput = nil } }
            ),
            presenting: pendingNonTextOutput,
            message: { selection in AppLocalized("\(selection.entry.model.displayName) outputs \(selection.modalityLabel) and usually can't drive an Agent task. Pick a text-output model for the session, or add this model to Available Models in Agent Loop so the agent can call it via minis-model-use when it needs to generate \(selection.modalityLabel).") }) { selection in

            CompatAlertAction(AppLocalized("Choose another model"), role: .cancel) {
                pendingNonTextOutput = nil

            }
            CompatAlertAction(AppLocalized("Use anyway")) {
                let entry = selection.entry
                let group = selection.group
                let isGroupBind = selection.isGroupBind
                pendingNonTextOutput = nil
                if isGroupBind, let group {
                    bindToGroup(group)
                } else {
                    bindToEntry(entry, inGroup: group)
                }

            }
        }
    }

    // MARK: - Non-text output guard

    private func nonTextOutputLabel(for model: LLMModel) -> String? {
        guard let modality = model.modalityOverride else { return nil }
        if modality.contains(.imageOutput) { return AppLocalized("image") }
        if modality.contains(.audioOutput) { return AppLocalized("audio") }
        if modality.contains(.videoOutput) { return AppLocalized("video") }
        return nil
    }

    private func handleEntryTap(_ entry: ModelEntry, inGroup group: ModelGroup? = nil) {
        if let label = nonTextOutputLabel(for: entry.model) {
            pendingNonTextOutput = PendingSelection(entry: entry, group: group, modalityLabel: label, isGroupBind: false)
            return
        }
        bindToEntry(entry, inGroup: group)
    }

    private func handleGroupTap(_ group: ModelGroup) {
        guard let sid = sessionId,
              let resolvedEntryId = ModelGroupRouter.resolve(group: group, sessionId: sid, store: store),
              let resolvedEntry = store.entry(for: resolvedEntryId) else {
            bindToGroup(group)
            return
        }
        if let label = nonTextOutputLabel(for: resolvedEntry.model) {
            pendingNonTextOutput = PendingSelection(entry: resolvedEntry, group: group, modalityLabel: label, isGroupBind: true)
            return
        }
        bindToGroup(group)
    }

    // MARK: - Session Binding

    private func resolveSessionId() async -> String? {
        if let sid = sessionId { return sid }
        return await ensureSessionId?()
    }

    private func bindToGroup(_ group: ModelGroup) {
        guard !bindingInFlight else { return }
        bindingInFlight = true
        Task { @MainActor in
            defer { bindingInFlight = false }
            guard let sid = await resolveSessionId() else { return }
            await SessionModelBinder.bind(group: group, sessionId: sid)
            presentationMode.wrappedValue.dismiss()
        }
    }

    private func bindToEntry(_ entry: ModelEntry, inGroup group: ModelGroup? = nil) {
        guard !bindingInFlight else { return }
        bindingInFlight = true
        Task { @MainActor in
            defer { bindingInFlight = false }
            guard let sid = await resolveSessionId() else { return }
            await SessionModelBinder.bind(entry: entry, inGroup: group, sessionId: sid)
            presentationMode.wrappedValue.dismiss()
        }
    }
}

/// Binds a session to a model group or a single model entry — shared by the
/// full picker and the composer's quick model sheet. [T-composer-model-capsule]
@MainActor
enum SessionModelBinder {
    static func bind(group: ModelGroup, sessionId sid: String) async {
        let store = ProviderConfigStore.shared
        let resolvedEntryId = ModelGroupRouter.resolve(group: group, sessionId: sid, store: store) ?? ""
        let source = SessionModelSource.group(groupId: group.id, resolvedEntryId: resolvedEntryId)
        let existing = store.binding(for: sid)
        let binding = SessionModelBinding(
            sessionId: sid,
            primarySource: source,
            subModelSource: existing?.subModelSource
        )
        store.setBinding(binding, for: sid)
        if let thinkLevel = group.defaultThinkingLevel {
            var cfg = store.inferenceConfig(for: sid) ?? SessionInferenceConfig()
            cfg.thinkingLevel = thinkLevel
            store.setInferenceConfig(cfg, for: sid)
        }
        NotificationCenter.default.post(
            name: .sessionModelBindingChanged,
            object: nil,
            userInfo: ["groupId": group.id, "sessionId": sid]
        )
        if !store.isPrivateRoute(sid), let entry = store.entry(for: resolvedEntryId) {
            await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id)
        }
    }

    static func entryBinding(_ entry: ModelEntry, groupID: String?, sessionID: String,
                             existing: SessionModelBinding?) -> SessionModelBinding {
        let source: SessionModelSource
        if let groupID {
            source = .group(groupId: groupID, resolvedEntryId: entry.id)
        } else {
            source = .directEntry(modelEntryId: entry.id)
        }
        return SessionModelBinding(sessionId: sessionID, primarySource: source, subModelSource: existing?.subModelSource)
    }

    static func bind(entry: ModelEntry, inGroup group: ModelGroup? = nil, sessionId sid: String) async {
        let store = ProviderConfigStore.shared
        let binding = entryBinding(entry, groupID: group?.id, sessionID: sid, existing: store.binding(for: sid))
        store.setBinding(binding, for: sid)
        // Update only after an actual session selection, never on a canceled
        // non-text confirmation or selection in the separate voice picker.
        if !store.isPrivateRoute(sid) { ModelOptimizationSettings.activeModelID = entry.model.id }
        if let group, let thinkLevel = group.defaultThinkingLevel {
            var cfg = store.inferenceConfig(for: sid) ?? SessionInferenceConfig()
            cfg.thinkingLevel = thinkLevel
            store.setInferenceConfig(cfg, for: sid)
        }
        var info: [String: Any] = ["sessionId": sid]
        if let group { info["groupId"] = group.id }
        NotificationCenter.default.post(
            name: .sessionModelBindingChanged,
            object: nil,
            userInfo: info
        )
        if !store.isPrivateRoute(sid) {
            await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id)
        }
    }
}

// MARK: - Compact Display Helper

@MainActor
struct SessionModelDisplay {
    let store: ProviderConfigStore
    var draftGroupId: String? = nil

    func displayName(for sessionId: String?) -> String {
        if sessionId == nil, let gid = draftGroupId,
           let group = store.group(for: gid) {
            return group.name
        }
        guard let sid = sessionId,
              let binding = store.binding(for: sid) else {
            return defaultDisplayName()
        }

        switch binding.primarySource {
        case .directEntry(let entryId, _):
            if let entry = store.entry(for: entryId) {
                return entry.model.displayName
            }
            return entryId
        case .group(let groupId, _):
            return store.group(for: groupId)?.name ?? "Group"
        }
    }

    func resolvedDetail(for sessionId: String?) -> (providerLabel: String, modelName: String)? {
        if sessionId == nil, let gid = draftGroupId {
            return resolvedDetail(forGroupId: gid)
        }
        guard let sid = sessionId,
              let binding = store.binding(for: sid) else {
            return defaultResolvedDetail()
        }

        let entryId: String
        switch binding.primarySource {
        case .directEntry(let eid, _): entryId = eid
        case .group(_, let eid): entryId = eid
        }

        guard let entry = store.entry(for: entryId),
              let instance = store.instance(for: entry.providerInstanceId) else { return nil }
        return (instance.label, entry.model.displayName)
    }

    private func defaultResolvedDetail() -> (providerLabel: String, modelName: String)? {
        guard let groupId = store.defaultPrimaryGroupId else { return nil }
        return resolvedDetail(forGroupId: groupId)
    }

    /// [T-codex-fast-mode] Resolve the ProviderInstance AND model id behind
    /// the session's active model — same resolution order as resolvedDetail
    /// (draft group → binding → default group). Callers inspect
    /// credentialType/providerType/model (e.g. the "..." menu's Fast Mode
    /// gate: Responses-API providers with a gpt-family model).
    func resolvedInstanceAndModel(for sessionId: String?) -> (instance: ProviderInstance, modelId: String)? {
        if sessionId == nil, let gid = draftGroupId {
            return resolvedInstanceAndModel(forGroupId: gid)
        }
        guard let sid = sessionId,
              let binding = store.binding(for: sid) else {
            guard let groupId = store.defaultPrimaryGroupId else { return nil }
            return resolvedInstanceAndModel(forGroupId: groupId)
        }
        let entryId: String
        switch binding.primarySource {
        case .directEntry(let eid, _): entryId = eid
        case .group(_, let eid): entryId = eid
        }
        guard let entry = store.entry(for: entryId),
              let instance = store.instance(for: entry.providerInstanceId) else { return nil }
        return (instance, entry.model.id)
    }

    private func resolvedInstanceAndModel(forGroupId groupId: String) -> (instance: ProviderInstance, modelId: String)? {
        guard let group = store.group(for: groupId) else { return nil }
        let resolved = group.memberEntryIds.lazy.compactMap { eid -> (ProviderInstance, String)? in
            guard let entry = store.entry(for: eid), !entry.isHidden,
                  let instance = store.instance(for: entry.providerInstanceId),
                  instance.isEnabled, instance.hasAnyCredential else { return nil }
            return (instance, entry.model.id)
        }.first
        if let resolved { return resolved }
        guard let firstEntryId = group.memberEntryIds.first,
              let entry = store.entry(for: firstEntryId),
              let instance = store.instance(for: entry.providerInstanceId) else { return nil }
        return (instance, entry.model.id)
    }

    private func resolvedDetail(forGroupId groupId: String) -> (providerLabel: String, modelName: String)? {
        guard let group = store.group(for: groupId) else { return nil }
        let resolved = group.memberEntryIds.lazy.compactMap { eid -> (ProviderInstance, ModelEntry)? in
            guard let entry = store.entry(for: eid), !entry.isHidden,
                  let instance = store.instance(for: entry.providerInstanceId),
                  instance.isEnabled, instance.hasAnyCredential else { return nil }
            return (instance, entry)
        }.first
        if let (instance, entry) = resolved {
            return (instance.label, entry.model.displayName)
        }
        guard let firstEntryId = group.memberEntryIds.first,
              let entry = store.entry(for: firstEntryId),
              let instance = store.instance(for: entry.providerInstanceId) else { return nil }
        return (instance.label, entry.model.displayName)
    }

    func isGroupBound(for sessionId: String?) -> Bool {
        if sessionId == nil, let gid = draftGroupId,
           store.group(for: gid) != nil {
            return true
        }
        guard let sid = sessionId,
              let binding = store.binding(for: sid) else { return false }
        if case .group = binding.primarySource { return true }
        return false
    }

    private func defaultDisplayName() -> String {
        if let groupId = store.defaultPrimaryGroupId,
           let group = store.group(for: groupId) {
            return group.name
        }
        return AppLocalized("No model selected")
    }
}

// MARK: - Composer quick model sheet [T-composer-model-capsule]

/// The sheet behind the composer's model capsule (Claude style): the model
/// groups with the current one checked, the thinking level, and "More Models"
/// for the full picker.
struct ComposerModelSheet: View {
    let sessionId: String?
    let draftGroupId: String?
    let ensureSessionId: () async -> String
    let currentLevel: ThinkingLevel
    let availableLevels: [ThinkingLevel]
    let onSelectLevel: (ThinkingLevel) -> Void
    let onClose: () -> Void
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var showLevels = false

    private var binding: SessionModelBinding? {
        sessionId.flatMap { store.binding(for: $0) }
    }

    private var currentGroupId: String? {
        if let binding {
            if case .group(let gid, _) = binding.primarySource { return gid }
            return nil
        }
        return draftGroupId ?? store.defaultPrimaryGroupId
    }

    /// A model the session uses directly (not through a group).
    private var directEntry: ModelEntry? {
        guard let binding, case .directEntry(let eid, _) = binding.primarySource else { return nil }
        return store.entry(for: eid)
    }

    /// "Provider · Model" for the model a group would use first.
    private func detail(for group: ModelGroup) -> String {
        let usable = group.memberEntryIds.lazy.compactMap { eid -> (ProviderInstance, ModelEntry)? in
            guard let entry = self.store.entry(for: eid), !entry.isHidden,
                  let instance = self.store.instance(for: entry.providerInstanceId),
                  instance.isEnabled, instance.hasAnyCredential else { return nil }
            return (instance, entry)
        }.first
        guard let (instance, entry) = usable else {
            return AppLocalized("No available model")
        }
        let more = group.memberEntryIds.count > 1 ? " · " + AppLocalized("\(group.memberEntryIds.count) models") : ""
        return instance.label + " · " + entry.model.displayName + more
    }

    private var recommendedLevel: ThinkingLevel {
        currentGroupId.flatMap { store.group(for: $0)?.defaultThinkingLevel } ?? .medium
    }

    var body: some View {
        let chatGroups = store.conversationModelGroups
        CompatNavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    card {
                        if let entry = directEntry {
                            row(title: entry.model.displayName,
                                subtitle: store.instance(for: entry.providerInstanceId)?.label ?? "",
                                checked: true) { }
                            if !chatGroups.isEmpty { Divider().padding(.leading, 20) }
                        }
                        ForEach(Array(chatGroups.enumerated()), id: \.element.id) { index, group in
                            row(title: group.name, subtitle: detail(for: group),
                                checked: directEntry == nil && group.id == currentGroupId) {
                                select(group)
                            }
                            if index < chatGroups.count - 1 { Divider().padding(.leading, 20) }
                        }
                    }
                    if !availableLevels.isEmpty {
                        card {
                            Button { showLevels = true } label: {
                                HStack(spacing: 8) {
                                    Text(AppLocalized("Thinking Level"))
                                        .font(.system(size: 17))
                                        .foregroundColor(.primary)
                                    if currentLevel == recommendedLevel {
                                        Text(AppLocalized("Recommended"))
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(.secondary)
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                    }
                                    Spacer()
                                    Text(currentLevel.displayName)
                                        .font(.system(size: 16))
                                        .foregroundColor(.secondary)
                                    Image(systemName: CompatSymbol.resolve("chevron.right"))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(Color(UIColor.tertiaryLabel))
                                }
                            }
                            .buttonStyle(SettingsNavigationButtonStyle())
                            .listRowInsets(EdgeInsets())
                        }
                    }
                    card {
                        NavigationLink {
                            SessionModelPicker(sessionId: sessionId, ensureSessionId: ensureSessionId)
                                .settingsNavigationResponse()
                        } label: {
                            HStack {
                                Text(AppLocalized("More Models"))
                                    .font(.system(size: 17))
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: CompatSymbol.resolve("chevron.right"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 18)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(SettingsNavigationPlainButtonStyle())
                    }
                }
                .padding(16)
            }
            .background(Color(UIColor.systemGroupedBackground).edgesIgnoringSafeArea(.all))
            .navigationTitle(LKey("Choose Model"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: CompatSymbol.resolve("xmark"))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.primary)
                    }
                    .accessibilityLabel(AppLocalized("Close"))
                }
            }
        }
        .sheet(isPresented: $showLevels) {
            ThinkingLevelSheetView(
                currentLevel: currentLevel,
                availableLevels: availableLevels,
                onSelect: { level in
                    onSelectLevel(level)
                    showLevels = false
                }
            )
            .compatDetents([.medium])
            .settingsNavigationResponse()
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: 22).fill(Color(UIColor.secondarySystemGroupedBackground)))
    }

    private func row(title: String, subtitle: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.system(size: 17))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if checked {
                    Image(systemName: CompatSymbol.resolve("checkmark"))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
            }
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
    }

    private func select(_ group: ModelGroup) {
        Task { @MainActor in
            let sid: String
            if let sessionId { sid = sessionId } else { sid = await ensureSessionId() }
            await SessionModelBinder.bind(group: group, sessionId: sid)
            onClose()
        }
    }
}
