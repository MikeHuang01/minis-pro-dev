//
//  SessionMemoryView.swift
//  MinisApp
//
//  Shows all memory used in the current session: auto-injected + tool-recalled.
//

import SwiftUI

/// Session picker is deliberately separate from the home default picker.
@MainActor
struct R29soul41SessionSoulPicker: View {
    @ObservedObject var vm: AIChatViewModel
    @State private var catalog: SoulPersonalityLibrary?
    @State private var showManagement = false

    var body: some View {
        let owner = vm.r20SessionHandle
        let generation = vm.sessionGeneration
        let scope = vm.memoryScopeID
        let requested = vm.r29soul41RequestedSoul
        let legacy = SoulPersonalityLibrary.legacySelectionID
        let primary = SoulPersonalityLibrary.primary
        let selected = (requested == nil || requested == legacy) ? legacy
            : (catalog?.resolvedSelection(requested, fallback: R29soul41SessionSelection.defaultID) ?? primary)
        let primaryName = SoulStore.displayName(for: SoulStore.cachedMetadata.name)
        let legacyName = R29soul41Text("所有已启用人格", "All enabled personalities")
        let title = selected == legacy ? legacyName
            : (catalog?.additional.first { $0.selectionID == selected }?.displayName ?? primaryName)
        let choose: (String) -> Void = { id in
            vm.r29soul41SelectSoul(id, owner: owner, generation: generation, scope: scope)
        }
        return Menu {
            if let catalog {
                option(primaryName, id: primary, selected: selected, choose: choose)
                ForEach(catalog.additional.filter { $0.enabled }) { document in
                    option(document.displayName, id: document.selectionID, selected: selected, choose: choose)
                }
                option(legacyName, id: legacy, selected: selected, choose: choose)
            }
            Button {
                guard vm.r29soul41CanChangeSessionSoul, vm.r20CanCommit(owner),
                      generation == vm.sessionGeneration, scope == vm.memoryScopeID else { return }
                showManagement = true
            } label: {
                Label(R29soul41Text("管理 Soul…", "Manage Souls…"), systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack {
                Label(R29soul41Text("当前会话的 Soul", "Soul (current session)"), systemImage: "person.crop.circle")
                Spacer(minLength: 8)
                Text(title).foregroundColor(.secondary).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
        }
        .disabled(!vm.r29soul41CanChangeSessionSoul)
        .accessibilityValue(Text(title))
        .task(id: owner) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: R29soul41SessionSelection.changed)) { _ in reload() }
        .onChange(of: vm.r29soul41ShowsSessionSoul) { if !$0 { showManagement = false; catalog = nil } }
        .sheet(isPresented: $showManagement) {
            CompatNavigationStack { SoulSettingsView(onDismiss: { showManagement = false }) }
        }
    }

    private func option(_ name: String, id: String, selected: String, choose: @escaping (String) -> Void) -> some View {
        Button { choose(id) } label: {
            if id == selected { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }

    private func reload() {
        guard vm.r29soul41ShowsSessionSoul else { catalog = nil; return }
        catalog = try? SoulPersonalityLibrary.load()
    }
}

@MainActor
struct SessionMemoryView: View {
    @ObservedObject var vm: AIChatViewModel
    @AppStorage("memory.global.enabled") private var masterEnabled = true
    @Environment(\.presentationMode) private var presentationMode
    /// [T-memory-per-file-injection] Bumped whenever a per-file switch changes
    /// (here, in another view, or from a settings reset) so the background scan
    /// re-reads the persisted policy and files.
    @State private var refreshToken = 0
    @State private var failedPreferenceOwner: SessionHandle?
    @State private var preferenceRetry = 0
    private struct PrivateFileRequest: Equatable {
        let owner: SessionHandle
        let enabled: Bool
        let revision: Int
    }
    struct PrivateFile: Identifiable, Sendable {
        let id: String
        let hasContent: Bool
        var global: Bool { id == MemoryInjectionPolicy.globalFileName }

        func selectable(deviceAllowed: Bool) -> Bool {
            deviceAllowed && (global || hasContent)
        }
    }
    @State private var privateListing: (owner: SessionHandle, files: [PrivateFile])?

    private struct FileRequest: Equatable, Sendable {
        let scope: String
        let memory: Bool
        let soul: Bool
        let requestedSoul: String?
        let fallbackSoul: String
        let soulBodyEnabled: Bool
        let revision: Int
    }
    @State private var snapshot: (request: FileRequest, rows: [AutoItem])?
    private var fileRequest: FileRequest {
        FileRequest(scope: vm.memoryScopeID, memory: masterEnabled && vm.memoryEnabled,
                    soul: !vm.isHelper && vm.sessionSoulEnabled && SoulPersonalityLibrary.primaryEnabledForPrompt(),
                    requestedSoul: vm.r29soul41RequestedSoul, fallbackSoul: R29soul41SessionSelection.defaultID,
                    soulBodyEnabled: !vm.isHelper && vm.sessionSoulEnabled,
                    revision: refreshToken)
    }

    var body: some View {
        if vm.r20WillUsePrivateStorage {
            privateMemorySettings
        } else {
            ordinaryMemorySettings
        }
    }

    // No ordinary file editor, SOUL switch, reset menu, or UserDefaults writes
    // while viewing a private root. All reads share the card's consent gate.
    private var privateMemorySettings: some View {
        let owner = vm.r20SessionHandle
        let enabled = masterEnabled && vm.r20MemoryPolicy.mode == .recallOnly
        let request = PrivateFileRequest(owner: owner, enabled: enabled, revision: refreshToken)
        let files = privateListing?.owner == owner ? privateListing?.files ?? [] : []
        let blocked = vm.memoryScopeExclusions
        let injected = Set(files.lazy.filter { !$0.global && !blocked.contains($0.id) }
            .prefix(MemoryInjectionPolicy.maxInjectedDailyLogs).map(\.id))
        return CompatNavigationStack {
            List {
                Section {
                    R21SessionMemoryToggle(vm: vm, compact: false)
                } footer: {
                    if vm.isProcessing {
                        Text(R20UIStrings.text("请在回答结束后更改记忆设置。", "Change memory after this reply finishes."))
                    } else {
                        Text(vm.r20MemoryPolicy.r20DisplayDisclosure ?? R20UIStrings.text("本次对话不使用记忆。", "This chat does not use memory."))
                    }
                }
                if enabled {
                    Section {
                        if privateListing?.owner != owner { ProgressView() }
                        ForEach(files) { file in
                            privateFileRow(file, owner: owner, selected: !blocked.contains(file.id),
                                           injected: file.global || injected.contains(file.id))
                        }
                    } header: {
                        Text(AppLocalized("Auto-injected"))
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(AppLocalized("memory_session_daily_limit"))
                            Text(R20UIStrings.text("关闭的文件也不参与记忆检索。仅本次临时会话可读取，不写回记忆；重启应用后需重新授权。", "Excluded files are also omitted from memory search. Read-only for this temporary chat. Allow again after restarting the app."))
                        }
                    }
                }
            }
            .task(id: request) {
                guard enabled else { privateListing = nil; return }
                let work = Task.detached(priority: .utility) { Self.privateFiles() }
                let result = await withTaskCancellationHandler {
                    await work.value
                } onCancel: { work.cancel() }
                guard !Task.isCancelled, owner == vm.r20SessionHandle, vm.r20WillUsePrivateStorage,
                      vm.r20MemoryPolicy.mode == .recallOnly else { return }
                privateListing = (owner, result)
            }
            .onReceive(NotificationCenter.default.publisher(for: .memoryFilesDidChange)) { _ in refreshToken &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: MemoryInjectionPolicy.didChangeNotification)) { _ in refreshToken &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshToken &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in refreshToken &+= 1 }
            .navigationTitle(LKey("Memories in Session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
    }

    private func privateFileRow(_ file: PrivateFile, owner: SessionHandle, selected: Bool, injected: Bool) -> some View {
        let allowed = MemoryInjectionPolicy.isInjectionEnabled(file.id)
        let detail: String
        let selectable = file.selectable(deviceAllowed: allowed)
        if !allowed { detail = R20UIStrings.text("已在设备上停用", "Disabled on this device") }
        else if !selected { detail = AppLocalized("Off — not injected") }
        else if !file.hasContent { detail = AppLocalized("Empty") }
        else if !injected { detail = AppLocalized("On — over the 3-log limit, not injected") }
        else { detail = R20UIStrings.text("下次回答预计只读参考", "Eligible for read-only recall on the next reply") }
        return Toggle(isOn: Binding(get: { selectable && selected }, set: { value in
            vm.r22SetPrivateFile(file.id, enabled: value, owner: owner)
        })) {
            row(name: file.id, detail: detail, icon: file.global ? "star.fill" : "doc.text", dimmed: !selected || !injected)
        }
        .disabled(!selectable || vm.isProcessing || vm.r20IsSending)
    }

    // Read only metadata. The private sheet never retains a copy of the user's
    // memory text, nor does it open the ordinary editor or a write-capable URL.
    nonisolated private static func privateFiles() -> [PrivateFile] {
        let root = AIChatViewModel.minisMemoryPersistentDir
        func present(_ name: String) -> Bool {
            let url = root.appendingPathComponent(name)
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true else { return false }
            return (info.fileSize ?? 0) > 0
        }
        let global = MemoryInjectionPolicy.globalFileName
        var files = [PrivateFile(id: global, hasContent: present(global))]
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        for offset in 0..<MemoryInjectionPolicy.dailyLookbackDays {
            guard !Task.isCancelled, let day = calendar.date(byAdding: .day, value: -offset, to: now) else { break }
            let name = format.string(from: day) + ".md"
            if present(name) { files.append(PrivateFile(id: name, hasContent: true)) }
        }
        return files
    }

    private var ordinaryMemorySettings: some View {
        let request = fileRequest
        let owner = vm.r20SessionHandle
        let activity = toolMemories
        // Keep the same rows mounted across file-only refreshes. Never show
        // another session's snapshot or a row hidden by a gate change.
        let reusable = snapshot?.request.scope == request.scope && snapshot?.request.memory == request.memory && snapshot?.request.soul == request.soul
            && snapshot?.request.requestedSoul == request.requestedSoul && snapshot?.request.fallbackSoul == request.fallbackSoul
            && snapshot?.request.soulBodyEnabled == request.soulBodyEnabled
        let rows = reusable ? (snapshot?.rows ?? []) : []
        return CompatNavigationStack {
            List {
                if vm.r29soul41ShowsSessionSoul {
                    Section {
                        R29soul41SessionSoulPicker(vm: vm)
                    } footer: {
                        Text(R29soul41Text("所有 Soul 共用记忆。切换 Soul 不会改变聊天历史或记忆权限。",
                            "All souls share memory. Changing the soul does not change chat history or memory permissions."))
                    }
                }
                Section {
                    Toggle(AppLocalized("memory_session_enabled"), isOn: Binding(
                        get: { masterEnabled && vm.memoryEnabled },
                        set: { if owner == vm.r20SessionHandle { vm.setSessionMemoryEnabled($0) } }
                    ))
                    .disabled(!masterEnabled || !vm.memoryPreferenceReady || vm.isHelper)
                    if masterEnabled && vm.memoryEnabled && vm.sessionId != nil && !vm.isHelper {
                        Toggle(R20UIStrings.text("仅参考已有记忆", "Read memory only"), isOn: Binding(
                            get: { vm.ordinaryMemoryReadOnly },
                            set: { vm.setOrdinaryMemoryReadOnly($0, owner: owner) }
                        )).disabled(vm.isProcessing || vm.r20IsSending)
                    }
                    if !vm.isHelper && !vm.memoryPreferenceReady && failedPreferenceOwner == owner {
                        Button(R20UIStrings.text("重新读取记忆设置", "Retry loading memory settings")) {
                            preferenceRetry &+= 1
                        }
                    }
                } footer: {
                    Text(sessionStatusText)
                }
                // Section 1: Auto-injected memories
                Section {
                    ForEach(rows, id: \.fileName) { item in
                        HStack(spacing: 8) {
                            NavigationLink {
                                MemoryContentView(title: item.name, content: item.content, fileURL: item.fileURL)
                            } label: {
                                row(name: item.name, detail: item.detail, icon: item.icon,
                                    dimmed: !item.hasContent ? false : !item.isInjected)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle(AppLocalized("Inject into system prompt"), isOn: injectionBinding(for: item))
                                .labelsHidden()
                                .fixedSize()
                                .disabled(!item.hasContent || !deviceAllows(item))
                                .accessibilityLabel(Text(item.fileName))
                        }
                    }
                } header: {
                    Text(AppLocalized("Auto-injected"))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(AppLocalized("Loaded into system prompt at the start of each agent turn."))
                        Text(AppLocalized("memory_session_files_footer"))
                        Text(AppLocalized("memory_session_soul_footer"))
                        Text(AppLocalized("memory_session_daily_limit"))
                    }
                }

                // Section 2: Tool-recalled memories
                if !activity.isEmpty {
                    Section {
                        ForEach(activity) { item in
                            NavigationLink {
                                if item.isWrite {
                                    MemoryWriteDetailView(item: item)
                                } else {
                                    MemoryGetDetailView(item: item)
                                }
                            } label: {
                                row(name: item.title, detail: item.detail, icon: item.isWrite ? "square.and.pencil" : "magnifyingglass")
                            }
                        }
                    } header: {
                        Text(AppLocalized("Tool Activity"))
                    } footer: {
                        Text(AppLocalized("Memory reads and writes performed by the agent during this session."))
                    }
                }
            }
            .navigationTitle(LKey("Memories in Session"))
            .navigationBarTitleDisplayMode(.inline)
            // File IO and the 30-day walk never run in body or on a streaming redraw.
            .task(id: PreferenceRequest(owner: owner, retry: preferenceRetry)) {
                guard !vm.isHelper, !vm.memoryPreferenceReady else { return }
                failedPreferenceOwner = nil
                await vm.loadOrdinaryMemoryPreference(for: owner)
                guard !Task.isCancelled, vm.r20SessionHandle == owner, !vm.memoryPreferenceReady else { return }
                failedPreferenceOwner = owner
            }
            .task(id: request) {
                let scan = Task.detached(priority: .utility) { Self.loadRows(request) }
                let loadedRows = await withTaskCancellationHandler {
                    await scan.value
                } onCancel: { scan.cancel() }
                guard !Task.isCancelled, request == fileRequest else { return }
                snapshot = (request, loadedRows)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                refreshToken &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                refreshToken &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: MemoryInjectionPolicy.didChangeNotification)) { _ in
                refreshToken &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
                refreshToken &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: R29soul41SessionSelection.changed)) { _ in
                refreshToken &+= 1
            }
            .toolbar {
                ToolbarItemGroup(placement: .compatTopBarTrailing) {
                    if canResetSessionFiles {
                        let scope = vm.memoryScopeID
                        Menu {
                            Button {
                                guard scope == vm.memoryScopeID else { return }
                                resetSessionFiles()
                            } label: {
                                Label(AppLocalized("memory_session_reset"),
                                      systemImage: CompatSymbol.resolve("arrow.uturn.backward"))
                            }
                        } label: {
                            Image(systemName: CompatSymbol.resolve("ellipsis.circle"))
                        }
                        .accessibilityLabel(Text(AppLocalized("More")))
                    }
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
    }

    // MARK: - Status and reset

    private struct PreferenceRequest: Equatable {
        let owner: SessionHandle
        let retry: Int
    }

    /// Report the effective state without losing the saved preference when the
    /// master switch masks it, and without blaming the user for a helper or a
    /// session whose preference has not finished loading.
    private var sessionStatusText: String {
        if vm.isHelper {
            return AppLocalized("memory_session_helper_unavailable")
        }
        if !vm.memoryPreferenceReady {
            if failedPreferenceOwner == vm.r20SessionHandle {
                return R20UIStrings.text("暂时无法读取记忆设置，未启用记忆。", "Memory settings are unavailable. Memory remains off.")
            }
            return AppLocalized("Loading…")
        }
        if !masterEnabled {
            return AppLocalized("memory_global_off")
        }
        if !vm.sessionMemoryEnabled {
            return AppLocalized("memory_session_off")
        }
        if vm.ordinaryMemoryReadOnly {
            return R20UIStrings.text("本会话的记忆工具只读，不新增长期记忆。聊天记录仍正常保存。", "Memory tools are read-only for this chat. Chat history is still saved.")
        }
        return AppLocalized("memory_session_scope")
    }

    private var hasSessionFileOverrides: Bool {
        MemoryInjectionPolicy.hasSessionOverrides(sessionId: vm.memoryScopeID)
    }

    /// A helper may not change memory, and no menu is needed when there is
    /// nothing to restore. The master and session switches do not gate this:
    /// restoring file choices was allowed while either was off.
    private var canResetSessionFiles: Bool {
        !vm.isHelper && vm.memoryPreferenceReady && hasSessionFileOverrides
    }

    private func resetSessionFiles() {
        guard canResetSessionFiles else { return }
        MemoryInjectionPolicy.resetSessionOverrides(sessionId: vm.memoryScopeID)
        vm.resetFrozenDynamicPrompt()
    }

    // MARK: - Row

    private func row(name: String, detail: String, icon: String, dimmed: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve(icon))
                .foregroundColor(.pink)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .opacity(dimmed ? 0.5 : 1)
    }

    // MARK: - Auto-injected

    private enum AutoKind: Sendable {
        case soul, selectedSoul, global, daily
    }

    private struct AutoItem: Sendable {
        let fileName: String
        let kind: AutoKind
        let name: String
        let detail: String
        let icon: String
        let content: String
        let fileURL: URL?
        let hasContent: Bool
        /// The state shown on this file's switch. SOUL.md includes the global
        /// personality gate; memory files are only listed while memory is usable.
        let isEnabled: Bool
        /// True when the file will actually be in the next built prompt
        /// (enabled + non-empty +, for daily logs, inside the 3-log budget).
        let isInjected: Bool
    }

    /// Whether the user may change this file's session switch. Check device
    /// gates only: the session's own exclusion is the value being edited and
    /// must not disable its switch, or an excluded file could not be restored.
    private func deviceAllows(_ item: AutoItem) -> Bool {
        guard !vm.isHelper else { return false }
        switch item.kind {
        case .soul: return SoulPersonalityLibrary.primaryEnabledForPrompt()
        case .selectedSoul: return vm.r29soul41CanChangeSessionSoul
        case .global, .daily: return masterEnabled && vm.memoryEnabled && MemoryInjectionPolicy.isInjectionEnabled(item.fileName)
        }
    }

    private func injectionBinding(for item: AutoItem) -> Binding<Bool> {
        let scopeID = vm.memoryScopeID
        let owner = vm.r20SessionHandle
        let choice = vm.r29soul41RequestedSoul
        return Binding(get: { item.isEnabled }, set: { on in
            guard vm.memoryScopeID == scopeID, deviceAllows(item) else { return }
            guard vm.r20CanCommit(owner), choice == vm.r29soul41RequestedSoul else { return }
            MemoryInjectionPolicy.setInjectionEnabled(on, fileName: item.fileName, sessionId: scopeID)
            vm.resetFrozenDynamicPrompt()
        })
    }

    nonisolated private static func loadRows(_ request: FileRequest) -> [AutoItem] {
        guard !Task.isCancelled else { return [] }
        var items: [AutoItem] = []
        let fm = FileManager.default
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        let offDetail = AppLocalized("Off — not injected")
        let overLimitDetail = AppLocalized("On — over the 3-log limit, not injected")
        let emptyDetail = AppLocalized("Empty")

        // SOUL.md — listed first because it's the identity/personality
        // layer that SystemPromptBuilder.identitySection() injects at
        // the very top of every turn's system prompt. The Memory Sheet
        // previously only surfaced GLOBAL.md + daily logs, so users had
        // no way to confirm SOUL.md was reaching the model.
        let soulURL = memDir.appendingPathComponent("SOUL.md")
        let soulEnabled = request.soul
        if let library = try? SoulPersonalityLibrary.load(),
           let chosen = library.resolvedSelection(request.requestedSoul, fallback: request.fallbackSoul),
           let document = library.additional.first(where: { $0.selectionID == chosen }) {
            let hasContent = !document.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let injected = !SystemPromptBuilder.activePersonalities([document]).isEmpty && request.soulBodyEnabled
            let lineCount = document.body.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
            let detail = !hasContent ? emptyDetail : (injected
                ? String(format: AppLocalized("%lld lines (full)"), Int64(lineCount)) : offDetail)
            items.append(AutoItem(fileName: MemoryInjectionPolicy.soulFileName, kind: .selectedSoul,
                name: document.displayName, detail: detail, icon: "person.fill",
                content: hasContent ? document.body : AppLocalized("(empty)"), fileURL: nil,
                hasContent: hasContent, isEnabled: request.soulBodyEnabled, isInjected: injected))
        } else if fm.fileExists(atPath: soulURL.path),
           let content = try? String(contentsOf: soulURL, encoding: .utf8),
           !content.isEmpty {
            let lineCount = content.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.soulFileName,
                kind: .soul,
                name: "SOUL.md",
                detail: soulEnabled
                    ? String(format: AppLocalized("%lld lines (full)"), Int64(lineCount))
                    : offDetail,
                icon: "person.fill",
                content: content,
                fileURL: soulURL,
                hasContent: true,
                isEnabled: soulEnabled,
                isInjected: soulEnabled
            ))
        } else {
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.soulFileName,
                kind: .soul,
                name: "SOUL.md", detail: emptyDetail, icon: "person", content: AppLocalized("(empty)"), fileURL: soulURL,
                hasContent: false, isEnabled: soulEnabled, isInjected: false))
        }

        // GLOBAL.md
        guard request.memory, !Task.isCancelled else { return items }
        let globalURL = memDir.appendingPathComponent("GLOBAL.md")
        let globalEnabled = MemoryInjectionPolicy.isInjectionEnabled(MemoryInjectionPolicy.globalFileName, sessionId: request.scope)
        if fm.fileExists(atPath: globalURL.path),
           let content = try? String(contentsOf: globalURL, encoding: .utf8),
           !content.isEmpty {
            let lineCount = content.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.globalFileName,
                kind: .global,
                name: "GLOBAL.md",
                detail: globalEnabled
                    ? String(format: AppLocalized("%lld lines (full)"), Int64(lineCount))
                    : offDetail,
                icon: "star.fill",
                content: content,
                fileURL: globalURL,
                hasContent: true,
                isEnabled: globalEnabled,
                isInjected: globalEnabled
            ))
        } else {
            items.append(AutoItem(
                fileName: MemoryInjectionPolicy.globalFileName,
                kind: .global,
                name: "GLOBAL.md", detail: emptyDetail, icon: "star", content: AppLocalized("(empty)"), fileURL: globalURL,
                hasContent: false, isEnabled: globalEnabled, isInjected: false))
        }

        // [T-memory-per-file-injection] Every daily log in the look-back window
        // is listed, including switched-off ones (so they can be turned back
        // on). `isInjected` comes from the same policy the prompt loader uses:
        // the first 3 ENABLED logs are injected, the rest are visible but
        // marked as over the limit.
        for candidate in MemoryInjectionPolicy.dailyLogCandidates(sessionId: request.scope) {
            let detail: String
            if !candidate.isEnabled {
                detail = offDetail
            } else if !candidate.isInjected {
                detail = overLimitDetail
            } else if candidate.lineCount > 200 {
                detail = String(format: AppLocalized("%lld/%lld lines injected"),
                                Int64(candidate.previewLineCount), Int64(candidate.lineCount))
            } else {
                detail = String(format: AppLocalized("%lld lines (full)"), Int64(candidate.lineCount))
            }
            let label: String
            switch candidate.dayOffset {
            case 0: label = AppLocalized("Today")
            case 1: label = AppLocalized("Yesterday")
            // [T-memory-row-date-double] The daily rows used to read
            // "2026-12-26 — 2026-12-26.md": the label repeated the date that
            // the filename already carries. Keep one occurrence — the
            // localized day label when there is one, otherwise the filename
            // itself — and always give the whole row one VoiceOver sentence.
            default: label = ""
            }
            let rowName = label.isEmpty
                ? candidate.fileName
                : "\(label) — \(candidate.fileName)"
            items.append(AutoItem(
                fileName: candidate.fileName,
                kind: .daily,
                name: rowName,
                detail: detail,
                icon: "calendar",
                content: candidate.content,
                fileURL: memDir.appendingPathComponent(candidate.fileName),
                hasContent: true,
                isEnabled: candidate.isEnabled,
                isInjected: candidate.isInjected
            ))
        }

        return items
    }

    // MARK: - Tool memories

    struct ToolMemoryItem: Identifiable {
        let id: UUID
        let title: String
        let detail: String
        /// The tool result output (what the tool returned to the agent).
        let content: String
        let isWrite: Bool
        /// The original content written by memory_write, parsed from toolInputArgs.
        let writtenContent: String?
        /// Keywords used for memory_get search.
        let keywords: String?
    }

    private var toolMemories: [ToolMemoryItem] {
        var items: [ToolMemoryItem] = []
        for message in vm.messages {
            for block in message.blocks {
                guard case .memoryTool(let action) = block.kind else { continue }
                let isWrite = action == "memory_write"
                let summary = block.toolSummary ?? action

                var writtenContent: String?
                var keywords: String?

                if let argsJson = block.toolInputArgs,
                   let data = argsJson.data(using: .utf8),
                   let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if isWrite {
                        writtenContent = dict["content"] as? String
                    } else {
                        keywords = dict["keywords"] as? String
                    }
                }

                // Build a meaningful detail preview
                let detail: String
                if isWrite, let written = writtenContent {
                    // Show what was written
                    let firstLine = written.components(separatedBy: "\n").first(where: { !$0.isEmpty }) ?? ""
                    detail = String(firstLine.prefix(100))
                } else if !isWrite {
                    // Show keywords + result summary
                    let resultLines = block.content.components(separatedBy: "\n").filter { !$0.isEmpty }
                    if let kw = keywords, !kw.isEmpty {
                        let matchCount = resultLines.filter { $0.hasPrefix("---") || $0.hasPrefix("## ") }.count
                        detail = String(format: AppLocalized("Search: %@"), kw)
                            + (matchCount > 0
                                ? " (" + String(format: AppLocalized("%lld files"), Int64(matchCount)) + ")"
                                : "")
                    } else {
                        detail = String((resultLines.first ?? "").prefix(100))
                    }
                } else {
                    detail = String(block.content.prefix(100))
                }

                items.append(ToolMemoryItem(
                    id: block.id,
                    title: summary,
                    detail: detail,
                    content: block.content,
                    isWrite: isWrite,
                    writtenContent: writtenContent,
                    keywords: keywords
                ))
            }
        }
        return items
    }
}

// MARK: - Content Detail

private struct MemoryContentView: View {
    let title: String
    let content: String
    let fileURL: URL?

    @State private var editedContent: String = ""
    @State private var isEditing = false
    @State private var saved = false

    var body: some View {
        Group {
            if isEditing {
                TextEditor(text: $editedContent)
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 8)
            } else {
                ScrollView {
                    Text(content)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .compatTextSelection(.enabled)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                if fileURL != nil {
                    if isEditing {
                        Button(AppLocalized("Save")) {
                            save()
                        }
                    } else {
                        Button {
                            editedContent = content
                            isEditing = true
                        } label: {
                            Image(systemName: CompatSymbol.resolve("pencil"))
                        }
                    }
                }
            }
        }
        .overlay(Group {
            if saved {
                Text(AppLocalized("Saved"))
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .compatBackground(CompatMaterial.ultraThin, in: Capsule())
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }, alignment: .bottom)
    }

    private func save() {
        guard let url = fileURL else { return }
        do {
            try editedContent.write(to: url, atomically: true, encoding: .utf8)
            NotificationCenter.default.post(name: MemoryInjectionPolicy.didChangeNotification, object: nil)
            // SOUL.md needs the same side effects SoulStore.save() does:
            // refresh the in-memory metadata cache (so the chat header /
            // SystemPromptBuilder pick up the new identity) and mark it
            // dirty for iCloud sync. Without these, edits in this sheet
            // would land on disk but the running app + peer devices
            // would keep using the stale identity until next launch.
            if url.lastPathComponent == "SOUL.md" {
                SoulStore.refreshCache()
                Task { await ChatStore.shared.markDirty(recordType: "SoulV2", recordId: "soul") }
            }
            isEditing = false
            withAnimation { saved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { saved = false }
            }
        } catch {
            // stay in editing mode on failure
        }
    }
}

// MARK: - Memory Write Detail (with revoke)

private struct MemoryWriteDetailView: View {
    let item: SessionMemoryView.ToolMemoryItem
    @Environment(\.presentationMode) private var presentationMode
    @State private var isEditing = false
    @State private var editedContent: String = ""
    @State private var showRevokeAlert = false
    @State private var revokeResult: String?
    @State private var showResultAlert = false
    @State private var saved = false

    var body: some View {
        Group {
            if isEditing {
                TextEditor(text: $editedContent)
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let written = item.writtenContent {
                            SectionHeader(title: AppLocalized("Written Content"))
                            Text(written)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal)
                                .compatTextSelection(.enabled)
                        }

                        SectionHeader(title: AppLocalized("Tool Result"))
                        Text(item.content)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal)
                            .compatTextSelection(.enabled)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                if isEditing {
                    Button(AppLocalized("Save")) { saveEdit() }
                } else {
                    if item.writtenContent != nil {
                        Button {
                            editedContent = item.writtenContent ?? ""
                            isEditing = true
                        } label: {
                            Image(systemName: CompatSymbol.resolve("pencil"))
                        }
                    }
                    Button {
                        showRevokeAlert = true
                    } label: {
                        Image(systemName: CompatSymbol.resolve("arrow.uturn.backward"))
                    }
                    .disabled(item.writtenContent == nil)
                }
            }
        }
        .overlay(Group {
            if saved {
                Text(AppLocalized("Saved"))
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .compatBackground(CompatMaterial.ultraThin, in: Capsule())
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }, alignment: .bottom)
        .compatAlert(AppLocalized("Revoke Memory"), isPresented: $showRevokeAlert,
            message: AppLocalized("Remove this memory entry from the daily log? This cannot be undone.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Revoke"), role: .destructive) {
                revokeResult = revokeEntry()
                showResultAlert = true

            }
        }
        .compatAlert(revokeResult ?? "", isPresented: $showResultAlert) {

            CompatAlertAction(AppLocalized("OK")) {
                if revokeResult?.hasPrefix("Removed") == true {
                    presentationMode.wrappedValue.dismiss()
                }

            }
        }
    }

    private func saveEdit() {
        guard let written = item.writtenContent else { return }
        let result = replaceEntryInLog(oldContent: written, newContent: editedContent)
        if result != nil {
            isEditing = false
            withAnimation { saved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation { saved = false }
            }
        }
    }

    /// Find entry matching `oldContent` in daily logs and replace its body with `newContent`.
    /// Returns the filename on success, nil on failure.
    private func replaceEntryInLog(oldContent: String, newContent: String) -> String? {
        let fm = FileManager.default
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"
        let candidates = [
            dateFmt.string(from: Date()),
            dateFmt.string(from: Date().addingTimeInterval(-86400))
        ]

        for dateStr in candidates {
            let fileURL = memDir.appendingPathComponent("\(dateStr).md")
            guard fm.fileExists(atPath: fileURL.path),
                  let fileContent = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }

            let pattern = "<!-- \\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2} -->\n"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }

            let nsContent = fileContent as NSString
            let matches = regex.matches(in: fileContent, range: NSRange(location: 0, length: nsContent.length))

            for (i, match) in matches.enumerated() {
                let contentStart = match.range.location + match.range.length
                let entryEnd: Int
                if i + 1 < matches.count {
                    entryEnd = matches[i + 1].range.location
                } else {
                    entryEnd = nsContent.length
                }

                let bodyRange = NSRange(location: contentStart, length: entryEnd - contentStart)
                let body = nsContent.substring(with: bodyRange)
                let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedOld = oldContent.trimmingCharacters(in: .whitespacesAndNewlines)

                if trimmedBody == trimmedOld {
                    let replacement = newContent.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
                    let newFileContent = nsContent.replacingCharacters(in: bodyRange, with: replacement)
                    if let _ = try? newFileContent.write(to: fileURL, atomically: true, encoding: .utf8) {
                        NotificationCenter.default.post(name: MemoryInjectionPolicy.didChangeNotification, object: nil)
                        return dateStr
                    }
                }
            }
        }
        return nil
    }

    /// [T-ios-memory-write-revoke] Delegates to the shared revoker, which the
    /// tool capsule's long-press menu uses too — the entry-deletion logic must
    /// not drift between the two entry points.
    private func revokeEntry() -> String {
        guard let written = item.writtenContent else {
            return AppLocalized("No written content to revoke.")
        }
        let result = MemoryWriteRevoker.revoke(writtenContent: written)
        NotificationCenter.default.post(name: MemoryInjectionPolicy.didChangeNotification, object: nil)
        return result
    }
}

// MARK: - Memory Get Detail

private struct MemoryGetDetailView: View {
    let item: SessionMemoryView.ToolMemoryItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let kw = item.keywords, !kw.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("magnifyingglass"))
                            .foregroundColor(.secondary)
                        Text(kw)
                            .font(.subheadline.bold())
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                }

                Text(item.content)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .compatTextSelection(.enabled)
            }
            .padding(.bottom)
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Section Header

private struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption.bold())
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal)
    }
}
