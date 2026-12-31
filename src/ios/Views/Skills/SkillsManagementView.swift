//
//  SkillsManagementView.swift
//  MinisApp
//
//  Settings-level skill management: list, import, edit, delete.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Sort options for the skills list. Mirrors the file browser's sort menu
/// (FileSortKey) with the two keys that make sense for skills.
enum SkillSortKey: String, CaseIterable, Identifiable {
    case name
    case modified

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        }
    }
}

struct SkillsManagementView: View {
    @ObservedObject private var store = SkillStore.shared
    @State private var showImportSheet = false
    @State private var showSkillsBrowser = false
    /// Open detail through the enclosing Settings navigation host. Keeping
    /// details in the same stack avoids a nested modal presenter on iOS 16.
    var onOpenSkill: ((String) -> Void)? = nil
    @State private var searchQuery = ""
    /// Top toast shared by "Force iCloud Sync All" and "Copy Source URL".
    @State private var toastMessage: String?
    @State private var pendingDelete: Skill?
    /// Bumped per toast so an older toast's timer cannot clear a newer one.
    @State private var toastToken = 0
    /// [R16-skills-list-refresh] One refresh per appearance of this screen.
    /// The skills list used to call `store.reload()` on EVERY `onAppear`, and
    /// dismissing the detail sheet brings the underlying list back into view —
    /// so closing the detail re-ran a synchronous SQLite read + one SKILL.md
    /// read per skill exactly while the sheet's dismissal animation and the
    /// List's re-layout were in flight. Everything the detail screen changes
    /// (rename / update / delete / file save) already writes through
    /// `SkillStore` directly, so that second reload bought nothing and only
    /// added main-thread work at the worst possible moment.
    @State private var didRunInitialRefresh = false
    /// Subscribed mirror of `SyncV2Bootstrap.isEnabled` so the
    /// Force-iCloud-Sync menu entry shows / hides reactively when
    /// the user flips the toggle in Settings.
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    @AppStorage("skillsList.sortKey") private var sortKeyRaw: String = SkillSortKey.name.rawValue
    @AppStorage("skillsList.sortAscending") private var sortAscending: Bool = true

    private var filteredSkills: [Skill] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? store.skills : store.skills.filter {
            $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
        let key = SkillSortKey(rawValue: sortKeyRaw) ?? .name
        let sorted: [Skill]
        switch key {
        case .name:
            sorted = base.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .modified:
            sorted = base.sorted { $0.updatedAt < $1.updatedAt }
        }
        return sortAscending ? sorted : sorted.reversed()
    }

    var body: some View {
        // Resolve offsets against exactly the rows rendered by this List.
        let filteredSkills = self.filteredSkills
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 9) {
                        Image(systemName: CompatSymbol.resolve("info.circle"))
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                        Text(AppLocalized("How the agent reads skills"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    Divider()
                    Text(AppLocalized("The agent first sees enabled skill names and descriptions (up to 20 skills, with each description capped at 200 characters). It reads a skill's SKILL.md after that skill is triggered."))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if store.skills.isEmpty {
                Section {
                    Text(AppLocalized("No skills installed. Tap + to import a SKILL.md from GitHub or paste one manually."))
                        .foregroundColor(.secondary)
                        .font(.subheadline)
                }
            } else if filteredSkills.isEmpty {
                Section {
                    Text(AppLocalized("No skills match \"\(searchQuery)\"."))
                        .foregroundColor(.secondary)
                        .font(.subheadline)
                }
            }

            Section {
                ForEach(filteredSkills) { skill in
                    HStack(spacing: 6) {
                        // Toggle stays outside the detail Button, so changing
                        // its state never also opens the skill detail.
                        Button {
                            if let onOpenSkill { onOpenSkill(skill.id) }
                            // [R16-skills-breadcrumbs] id hash only — no name/path.
                            CrashBreadcrumbs.record("skills.row.tap",
                                                    detail: "id=\(CrashBreadcrumbs.hash8(skill.id))")
                        } label: {
                            HStack(spacing: 0) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(skill.name).font(.body)
                                        sourceBadge(for: skill)
                                    }
                                    if !skill.description.isEmpty {
                                        Text(skill.description)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 8)
                            }
                        }
                        .buttonStyle(SkillRowSelectionStyle())
                        Toggle(AppLocalized(""), isOn: Binding(
                            get: { skill.isEnabled },
                            set: { store.setEnabled(skill.id, enabled: $0) }
                        ))
                        .labelsHidden()
                        // Keep the disclosure chevron visible while allowing
                        // it to open details independently of the Toggle.
                        Button {
                            onOpenSkill?(skill.id)
                        } label: {
                            Image(systemName: CompatSymbol.resolve("chevron.right"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressHighlightButtonStyle(shape: RoundedRectangle(cornerRadius: 8)))
                        .accessibilityHidden(true)
                    }
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(SkillRowFill())
                    .listRowInsets(EdgeInsets())
                    .modifier(SkillSourceURLContextMenu(url: skill.importSource.copyableURL) {
                        showToast(AppLocalized("Source URL copied"))
                    })
                }
                .onDelete { offsets in
                    guard offsets.count == 1, let index = offsets.first,
                          filteredSkills.indices.contains(index) else { return }
                    pendingDelete = filteredSkills[index]
                }
            }
        }
        .compatAlert(AppLocalized("Delete Skill"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete,
            message: { "\($0.name) (\($0.id))\n" + AppLocalized("Are you sure you want to delete this skill? This action cannot be undone.") }) { target in
            CompatAlertAction(AppLocalized("Delete"), role: .destructive) {
                do { try store.deleteSkill(target) }
                catch { showToast(error.localizedDescription) }
            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) { }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Skills"))
        // Match the Settings root's inline navigation bar from the first
        // transition frame. The default `.automatic` style can negotiate a
        // different title/search-drawer geometry for a List destination while
        // the push is underway; keep both sides on the same title mode.
        .navigationBarTitleDisplayMode(.inline)
        .compatSearchable(text: $searchQuery, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: AppLocalized("Search skills"))
        // [R16-skills-list-refresh] Asynchronous, coalesced, one publish — and
        // only once per appearance of this screen, so a detail-sheet dismissal
        // no longer triggers a second load while the dismissal animates.
        .onAppear {
            guard !didRunInitialRefresh else { return }
            didRunInitialRefresh = true
            CrashBreadcrumbs.record("skills.list.appear", detail: "n=\(store.skills.count)")
            store.reload(reason: "list.appear")
        }
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                // Sort menu — same structure as the file browser's (sort-key
                // picker + direction toggle), persisted via AppStorage.
                Menu {
                    Picker(selection: $sortKeyRaw) {
                        ForEach(SkillSortKey.allCases) { key in
                            Text(key.label).tag(key.rawValue)
                        }
                    } label: {
                        Text(AppLocalized("Sort By"))
                    }
                    Button {
                        sortAscending.toggle()
                    } label: {
                        Label(
                            sortAscending ? AppLocalized("Ascending") : AppLocalized("Descending"),
                            systemImage: CompatSymbol.resolve(sortAscending ? "arrow.up" : "arrow.down")
                        )
                    }
                } label: {
                    Image(systemName: CompatSymbol.resolve("arrow.up.arrow.down"))
                }
            }
            ToolbarItem(placement: .compatTopBarTrailing) {
                Menu {
                    Button {
                        showImportSheet = true
                    } label: {
                        Label(LKey("Import Skill"), systemImage: CompatSymbol.resolve("square.and.arrow.down"))
                    }
                    Button {
                        showSkillsBrowser = true
                    } label: {
                        Label(LKey("Minis Pro Skills"), systemImage: CompatSymbol.resolve("globe"))
                    }
                    // Skill iCloud sync is wired through SyncV2; hide the
                    // force-sync entry entirely when the user has the
                    // feature off in Settings (no-op otherwise).
                    if #available(iOS 17.0, *), iCloudSyncEnabled {
                        Divider()
                        Button {
                            forceSyncAllSkills()
                        } label: {
                            Label(LKey("Force iCloud Sync All"), systemImage: CompatSymbol.resolve("icloud.and.arrow.up"))
                        }
                    }
                } label: {
                    Image(systemName: CompatSymbol.resolve("plus"))
                }
            }
        }
        .sheet(isPresented: $showImportSheet) {
            ImportSkillSheet()
        }
        // [R16-skills-list-refresh] The browser can install skills through a
        // path that does not go through this store's mutators, so it still
        // needs an explicit external refresh on dismissal — now the async,
        // coalesced one instead of a synchronous `loadSkills()`.
        .fullScreenCover(isPresented: $showSkillsBrowser, onDismiss: {
            store.reload(reason: "browser.dismiss")
        }) {
            MinisSkillsBrowserView()
        }
        .overlay(Group {
            if let msg = toastMessage {
                Text(msg)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .compatBackground(Color.accentColor, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }, alignment: .top)
        .animation(.spring(response: 0.3), value: toastMessage)
    }

    private func forceSyncAllSkills() {
        let count = store.skills.count
        for s in store.skills { store.forceMarkDirty(s.id) }
        SyncCore.shared.scheduleSend(delay: 0.5)
        showToast(AppLocalized("Queued \(count) skills for sync"), seconds: 3)
    }

    private func showToast(_ message: String, seconds: Double = 2) {
        toastToken += 1
        let token = toastToken
        toastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if toastToken == token { toastMessage = nil }
        }
    }

    /// Icon shown beside a skill's name. [T-skill-source-icon-only]
    ///
    /// Purely a projection of the skill's REAL `importSource`. An earlier
    /// revision also guessed a "function" icon from words in the name and
    /// description (skill-creator → cube, pptx → rectangle, docx → richtext…),
    /// which invented provenance the store never recorded and made a file or
    /// session skill look first-party. That inference is gone: the icon now
    /// says only WHERE the skill came from.
    ///
    /// Bot (the agent) is the built-in origin, so `.bundled` renders the green
    /// box. Ordinary file imports and in-session creations are both non-bot
    /// document origins and render the yellow doc. URL imports stay visually
    /// distinguishable as a blue link.
    @ViewBuilder
    private func sourceBadge(for skill: Skill) -> some View {
        let origin = Self.displayOrigin(for: skill)
        switch origin {
        case .url:
            Image(systemName: CompatSymbol.resolve("link"))
                .font(.caption2)
                .foregroundColor(.blue)
                .accessibilityLabel(Text(AppLocalized("Imported from URL")))
        case .builtInBot:
            Image(systemName: CompatSymbol.resolve("cube"))
                .font(.caption2)
                .foregroundColor(.green)
                .accessibilityLabel(Text(Self.botAccessibilityLabel(for: skill)))
        case .fileOrSession:
            Image(systemName: CompatSymbol.resolve("doc"))
                .font(.caption2)
                .foregroundColor(.yellow)
                .accessibilityLabel(Text(AppLocalized(Self.isSessionSource(skill.importSource) ? "Session created" : "File import")))
        }
    }

    enum DisplayOrigin { case url, builtInBot, fileOrSession }

    /// Shipped values used ONLY as read-only evidence for the legacy orphan
    /// row. The store remains the single writer of provenance.
    static func isSessionSource(_ source: SkillImportSource) -> Bool {
        if case .session = source { return true }
        return false
    }

    /// Display-only projection of the persisted source. NEVER writes back.
    ///
    /// A legacy orphan scan registers every untracked SKILL.md it finds with
    /// `.session` — including a copy of the shipped `skill-creator` that the
    /// agent re-created on disk. The store keeps that truth (the row really is
    /// a session row); only the ICON is restored, and only when the in-memory
    /// body is byte-identical to the shipped one. Name, version and
    /// description are user-editable text and can be copied by a hand-made
    /// skill, so none of them is treated as proof.
    static func displayOrigin(for skill: Skill) -> DisplayOrigin {
        if case .url = skill.importSource { return .url }
        if case .bundled = skill.importSource { return .builtInBot }
        if isRestoredBundledBot(skill) { return .builtInBot }
        return .fileOrSession
    }

    static func isRestoredBundledBot(_ skill: Skill) -> Bool {
        guard isSessionSource(skill.importSource) else { return false }
        return SkillStore.matchesShippedSkillCreatorBody(skill)
    }

    /// The icon may show the built-in cube for a legacy session row, but
    /// VoiceOver must keep telling the REAL persisted origin.
    static func botAccessibilityLabel(for skill: Skill) -> String {
        if isSessionSource(skill.importSource) {
            return AppLocalized("Session copy of a built-in skill")
        }
        return AppLocalized("Built-in")
    }
}

/// Passes a native Button's pressed state to the complete skill row without
/// adding a competing gesture recognizer or coloring the button separately.
private struct SkillRowPressed: PreferenceKey {
    static var defaultValue: Bool { false }

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct SkillRowFill: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(SkillRowPressed.self) { pressed in
            (pressed ? PressFeedback.rowFill(colorScheme) : Color.clear)
                .allowsHitTesting(false)
        }
    }
}

private struct SkillRowSelectionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .preference(key: SkillRowPressed.self, value: configuration.isPressed)
    }
}

// MARK: - Copy Source URL

/// [T-skill-copy-source-url] Long-press "Copy Source URL" for a skill that was
/// installed from a URL. With no URL the view is returned untouched — no empty
/// context menu, so tap / swipe-to-delete / toggle behave exactly as before.
struct SkillSourceURLContextMenu: ViewModifier {
    let url: String?
    /// Menu title; the in-chat MCP detail reuses this for "Copy URL".
    var title: String = AppLocalized("Copy Source URL")
    let onCopied: () -> Void

    func body(content: Content) -> some View {
        if let url {
            content.contextMenu {
                Button {
                    UIPasteboard.general.string = url
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    onCopied()
                } label: {
                    Label(title, systemImage: CompatSymbol.resolve("link"))
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Import Sheet

private struct ImportSkillSheet: View {
    @Environment(\.presentationMode) private var presentationMode
    @State private var importMode: ImportMode = .url
    @State private var urlText = ""
    @State private var pastedContent = ""
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var showFilePicker = false

    enum ImportMode: String, CaseIterable {
        case url = "URL"
        case paste = "Paste"
        case file = "File"

        var label: String {
            switch self {
            case .url: return "URL"
            case .paste: return AppLocalized("Paste")
            case .file: return AppLocalized("File")
            }
        }
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Picker(AppLocalized("Import Method"), selection: $importMode) {
                    ForEach(ImportMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .padding(.horizontal)

                switch importMode {
                case .url:
                    Section(header: Text(LKey("GitHub URL"))) {
                        // [ios14] `prompt:` is iOS 15; the placeholder text
                        // becomes the field's title, which renders the same way.
                        TextField(AppLocalized("github.com/user/repo/blob/main/SKILL.md"), text: $urlText)
                            .compat14TextInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .compatTint(.primary)
                    }

                case .paste:
                    Section(header: Text(LKey("SKILL.md Content"))) {
                        TextEditor(text: $pastedContent)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 200)
                    }

                case .file:
                    Section(footer: Text(LKey("Supports SKILL.md, .skill, and .zip files."))) {
                        Button(AppLocalized("Choose File…")) {
                            showFilePicker = true
                            SettingsRowPressSignal.resolveAfterPresentation()
                        }
                        .buttonStyle(SettingsNavigationButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle(LKey("Import Skill"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    if importMode != .file {
                        Button(AppLocalized("Import")) { performImport() }
                            .disabled(isImporting || (importMode == .url ? urlText.isEmpty : pastedContent.isEmpty))
                    }
                }
            }
            .compatOverlay {
                if isImporting {
                    ProgressView("Importing…")
                        .padding()
                        .compatBackground(CompatMaterial.ultraThin, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(isPresented: $showFilePicker) {
                SkillFileDocumentPicker { result in
                    do {
                        switch result {
                        case .text(let content):
                            _ = try SkillStore.shared.importSkill(content: content, source: .file)
                        case .archiveURL(let url):
                            _ = try SkillStore.shared.importFromArchive(at: url)
                            try? FileManager.default.removeItem(at: url)
                        }
                        presentationMode.wrappedValue.dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func performImport() {
        errorMessage = nil
        isImporting = true

        Task { @MainActor in
            do {
                switch importMode {
                case .url:
                    _ = try await SkillStore.shared.importFromGitHub(urlString: urlText.trimmingCharacters(in: .whitespacesAndNewlines))
                case .paste:
                    _ = try SkillStore.shared.importSkill(content: pastedContent, source: .file)
                case .file:
                    break // handled by file picker
                }
                presentationMode.wrappedValue.dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isImporting = false
        }
    }
}

// MARK: - File Picker

/// Callback receives either a plain-text SKILL.md content string or a file URL for archives.
private enum SkillFilePickResult {
    case text(String)
    case archiveURL(URL)
}

private struct SkillFileDocumentPicker: UIViewControllerRepresentable {
    let onImport: (SkillFilePickResult) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.plainText, .zip]
        // .skill files are zip archives with a custom extension
        if let skillType = UTType(filenameExtension: "skill", conformingTo: .zip) {
            types.append(skillType)
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onImport: onImport) }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onImport: (SkillFilePickResult) -> Void
        init(onImport: @escaping (SkillFilePickResult) -> Void) { self.onImport = onImport }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            let ext = url.pathExtension.lowercased()
            if ext == "zip" || ext == "skill" {
                // Copy to temp so we can access after security scope ends
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: tmp)
                if let _ = try? FileManager.default.copyItem(at: url, to: tmp) {
                    onImport(.archiveURL(tmp))
                }
            } else if let content = try? String(contentsOf: url, encoding: .utf8) {
                onImport(.text(content))
            }
        }
    }
}

// MARK: - Settings-style row icon

/// A circular colored badge with a white SF Symbol centered inside, used for
/// the skill detail action rows instead of a bare tinted glyph.
/// [T-skill-detail-icons][T-skill-icon-circular] Spec is copied VERBATIM from
/// the main Settings page rows (ContentView Agent Runtime / Appearance
/// sections): 9pt default-weight white glyph in a 21×21 colored circle —
/// keep the two surfaces identical; don't retune one without the other.
private struct SettingsActionIcon: View {
    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: CompatSymbol.resolve(systemImage))
            .settingsIconChrome(color, font: .system(size: 9), width: 25, height: 25)
    }
}

// MARK: - Skill Detail View

struct SkillDetailView: View {
    let skillId: String
    let onOpenFile: (String) -> Void
    @ObservedObject private var store = SkillStore.shared
    @State private var isUpdating = false
    @State private var showFilePicker = false
    @State private var updateError: String?
    @State private var updatedAgoText: String = ""
    @State private var shareZipURL: URL?
    @State private var editingName: String = ""
    @State private var isEditingName = false
    @State private var showRescanDone = false
    @State private var showForceSyncDone = false
    @State private var showSourceURLCopied = false
    @State private var pendingDelete: Skill?
    // [T-skill-detail-freeze] Everything the detail body shows that comes from
    // disk / the store is snapshotted here once on appearance (and refreshed
    // after each mutating action) instead of being recomputed inside `body`:
    // `latestFileModDate` ran a FileManager enumerator over the skill
    // directory and `listSkillFiles` walked both the Library and rootfs copies
    // on every SwiftUI re-render of this screen.
    //
    // [R16-skills-detail-snapshot] The snapshot is now ONE value, produced off
    // the main actor and published with a single assignment, so a refresh can
    // never be observed half-applied (new file list + stale modification date).
    @State private var snapshot: SkillDetailSnapshot = .empty
    /// Generation token: a snapshot that was superseded while its disk read ran
    /// is dropped instead of published. Prevents a slow refresh from an old
    /// action from overwriting a newer one.
    @State private var snapshotGeneration = 0
    @Environment(\.presentationMode) private var presentationMode
    /// Mirrors `SyncV2Bootstrap.isEnabled` so the per-skill Force iCloud
    /// Sync button shows / hides reactively when the user flips the
    /// iCloud Sync toggle in Settings. Same gating predicate used by
    /// the parent SkillsManagementView plus-menu (commit 47fd61ef).
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false

    private var skill: Skill? {
        store.skills.first(where: { $0.id == skillId })
    }

    private static func relativeTime(_ date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return AppLocalized("just now") }
        let minutes = seconds / 60
        if minutes < 60 { return String(format: AppLocalized("%lld min ago"), Int64(minutes)) }
        let hours = minutes / 60
        if hours < 24 { return String(format: AppLocalized("%lld hr ago"), Int64(hours)) }
        let days = hours / 24
        if days == 1 { return AppLocalized("1 day ago") }
        return String(format: AppLocalized("%lld days ago"), Int64(days))
    }

    var body: some View {
        List {
            if let skill {
                // ── Meta ──────────────────────────────────────────────
                Section {
                    HStack {
                        Text(AppLocalized("Name"))
                        Spacer()
                        if isEditingName {
                            TextField(AppLocalized("Skill name"), text: $editingName, onCommit: {
                                commitNameEdit()
                            })
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 200)
                            .compat14SubmitLabel(.done)
                        } else {
                            Text(skill.name)
                                .foregroundColor(skill.name == SkillStore.defaultSkillName ? .red : .secondary)
                            Button {
                                editingName = skill.name == SkillStore.defaultSkillName ? "" : skill.name
                                isEditingName = true
                            } label: {
                                Image(systemName: CompatSymbol.resolve("pencil"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    CompatLabeledContent(AppLocalized("Version"), value: skill.version)
                    if let modDate = snapshot.disk.latestModDate {
                        CompatLabeledContent(AppLocalized("Last Modified")) {
                            Text(Self.relativeTime(modDate))
                                .foregroundColor(.secondary)
                        }
                    }
                    CompatLabeledContent(AppLocalized("Source")) {
                        switch skill.importSource {
                        case .url(let url):
                            if showSourceURLCopied {
                                Text(AppLocalized("Copied"))
                                    .font(.caption)
                                    .foregroundColor(.green)
                            } else {
                                Text(url)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        case .file:
                            Text(AppLocalized("File import")).foregroundColor(.secondary)
                        case .bundled:
                            Text(AppLocalized("Built-in")).foregroundColor(.secondary)
                        case .session:
                            Text(AppLocalized("Session created")).foregroundColor(.secondary)
                        }
                    }
                    // [T-skill-copy-source-url] Long-press the Source row; the
                    // URL itself is truncated to one line, so copying is the
                    // only way to get all of it.
                    .modifier(SkillSourceURLContextMenu(url: skill.importSource.copyableURL) {
                        withAnimation { showSourceURLCopied = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            withAnimation { showSourceURLCopied = false }
                        }
                    })
                    CompatLabeledContent(AppLocalized("Usage")) {
                        Text(usageFrequencyLabel(snapshot.usageFrequency))
                            .foregroundColor(usageFrequencyColor(snapshot.usageFrequency))
                    }
                }

                // ── Update actions ────────────────────────────────────
                Section {
                    if case .url = skill.importSource {
                        Button { updateFromURL() } label: {
                            HStack {
                                Label(LKey("Update from URL"), systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath"))
                                Spacer()
                                if isUpdating {
                                    ProgressView()
                                } else {
                                    Text(updatedAgoText)
                                        .foregroundColor(.secondary)
                                        .font(.caption)
                                }
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                        .disabled(isUpdating)
                    }

                    Button {
                        showFilePicker = true
                        SettingsRowPressSignal.resolveAfterPresentation()
                    } label: {
                        Label {
                            Text(AppLocalized("Update from File…"))
                        } icon: {
                            SettingsActionIcon(systemImage: CompatSymbol.resolve("doc.badge.arrow.up"), color: .blue)
                        }
                    }
                    .buttonStyle(SettingsNavigationButtonStyle())
                    .listRowInsets(EdgeInsets())

                    Button {
                        store.rescanFromDisk(skillId)
                        refreshUpdatedAgo()
                        reloadDetailSnapshot()
                        showRescanDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showRescanDone = false }
                    } label: {
                        HStack {
                            Label {
                                Text(AppLocalized("Rescan from Disk"))
                            } icon: {
                                SettingsActionIcon(systemImage: CompatSymbol.resolve("arrow.clockwise"), color: .orange)
                            }
                            Spacer()
                            if showRescanDone {
                                Text(AppLocalized("Done")).foregroundColor(.green).font(.caption)
                            }
                        }
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                    .listRowInsets(EdgeInsets())

                    // Same iCloud-toggle gate the parent SkillsManagementView
                    // plus-menu uses (47fd61ef). Hide the button outright
                    // when iCloud sync is disabled — the action would no-op
                    // (markDirty + scheduleSend on a disabled engine).
                    if #available(iOS 17.0, *), iCloudSyncEnabled {
                        Button {
                            store.forceMarkDirty(skillId)
                            SyncCore.shared.scheduleSend(delay: 0.5)
                            showForceSyncDone = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { showForceSyncDone = false }
                        } label: {
                            HStack {
                                Label {
                                    Text(AppLocalized("Force iCloud Sync"))
                                } icon: {
                                    SettingsActionIcon(systemImage: CompatSymbol.resolve("icloud.and.arrow.up"), color: Color(UIColor.systemIndigo))
                                }
                                Spacer()
                                if showForceSyncDone {
                                    Text(AppLocalized("Queued")).foregroundColor(.green).font(.caption)
                                }
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                }

                // ── Body preview ──────────────────────────────────────
                if !snapshot.bodyPreview.isEmpty {
                    Section(header: Text(LKey("Description"))) {
                        Text(snapshot.bodyPreview)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(nil)
                    }
                }

                // ── File list ─────────────────────────────────────────
                Section(header: Text(LKey("Files"))) {
                    ForEach(snapshot.disk.files, id: \.self) { relativePath in
                        // Route by identity only. The list never measures file
                        // text. Returning refreshes the snapshot via onAppear.
                        SettingsActionButton {
                            CrashBreadcrumbs.record("skills.file.open",
                                                    detail: "id=\(CrashBreadcrumbs.hash8(skillId)) path=\(CrashBreadcrumbs.hash8(relativePath))")
                            onOpenFile(relativePath)
                        } label: {
                            HStack {
                                Label {
                                    Text(relativePath)
                                        .font(.system(.subheadline, design: .monospaced))
                                } icon: {
                                    Image(systemName: CompatSymbol.resolve(fileIcon(for: relativePath)))
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                                    .accessibilityHidden(true)
                            }
                        }
                        .listRowInsets(EdgeInsets())
                    }
                }

                if let updateError {
                    Section {
                        Text(updateError).foregroundColor(.red).font(.caption)
                    }
                }

                // ── Delete ───────────────────────────────────────────
                Section {
                    CompatRoleButton(.destructive) {
                        pendingDelete = skill
                    } label: {
                        HStack {
                            Spacer()
                            Label(LKey("Delete Skill"), systemImage: CompatSymbol.resolve("trash"))
                            Spacer()
                        }
                    }
                }
            } else {
                Text(AppLocalized("Skill not found.")).foregroundColor(.secondary)
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(skill?.name ?? AppLocalized("Skill"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The enclosing Settings stack already supplies Back and edge-swipe.
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button { shareSkill() } label: {
                    Image(systemName: CompatSymbol.resolve("square.and.arrow.up"))
                }
                .disabled(skill == nil)
            }
        }
        .onAppear {
            refreshUpdatedAgo()
            CrashBreadcrumbs.record("skills.detail.appear",
                                    detail: "id=\(CrashBreadcrumbs.hash8(skillId))")
            reloadDetailSnapshot()
        }
        .onDisappear {
            // [R16-skills-breadcrumbs] Records the close side of the sheet so a
            // future freeze can be localised to appear / work / disappear.
            CrashBreadcrumbs.record("skills.detail.hide",
                                    detail: "id=\(CrashBreadcrumbs.hash8(skillId))")
        }
        .sheet(isPresented: Binding(get: { shareZipURL != nil }, set: { if !$0 { cleanupShareZip() } })) {
            if let url = shareZipURL {
                ActivityView(activityItems: [url]) {
                    cleanupShareZip()
                }
            }
        }
        .sheet(isPresented: $showFilePicker) {
            SkillFileDocumentPicker { result in
                do {
                    switch result {
                    case .text(let newContent):
                        try store.updateSkillContent(skillId, newContent: newContent)
                    case .archiveURL(let url):
                        _ = try store.importFromArchive(at: url)
                        try? FileManager.default.removeItem(at: url)
                    }
                    updateError = nil
                } catch {
                    updateError = error.localizedDescription
                }
                refreshUpdatedAgo()
                reloadDetailSnapshot()
            }
        }
        .compatAlert(AppLocalized("Delete Skill"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete,
            message: { "\($0.name) (\($0.id))\n" + AppLocalized("Are you sure you want to delete this skill? This action cannot be undone.") }) { target in
            CompatAlertAction(AppLocalized("Delete"), role: .destructive) {
                do {
                    try store.deleteSkill(target)
                    presentationMode.wrappedValue.dismiss()
                } catch {
                    updateError = error.localizedDescription
                }
            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) { }
        }
    }

    private func usageFrequencyLabel(_ freq: SkillStore.UsageFrequency) -> String {
        switch freq {
        case .never:  return AppLocalized("Never Used")
        case .low:    return AppLocalized("Low Usage")
        case .regular: return AppLocalized("Regular Usage")
        case .high:   return AppLocalized("High Usage")
        }
    }

    private func usageFrequencyColor(_ freq: SkillStore.UsageFrequency) -> Color {
        switch freq {
        case .never:  return .secondary
        case .low:    return .blue
        case .regular: return .orange
        case .high:   return .green
        }
    }

    private func commitNameEdit() {
        isEditingName = false
        let newName = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, let skill, newName != skill.name else { return }
        store.renameSkill(skillId, newName: newName)
        refreshUpdatedAgo()
        reloadDetailSnapshot()
    }

    private func fileIcon(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "md":   return "doc.text"
        case "py":   return "doc.plaintext"
        case "sh":   return "terminal"
        case "json": return "curlybraces"
        case "yaml", "yml": return "list.bullet.indent"
        case "png", "jpg", "jpeg", "gif", "webp": return "photo"
        default:     return "doc"
        }
    }

    private func updateFromURL() {
        isUpdating = true
        updateError = nil
        Task { @MainActor in
            do {
                try await store.updateFromURL(skillId)
            } catch {
                updateError = error.localizedDescription
            }
            isUpdating = false
            refreshUpdatedAgo()
            reloadDetailSnapshot()
        }
    }

    private func cleanupShareZip() {
        // [T-mac-share-save-race] Do NOT delete the exported zip here. On Mac
        // (Designed for iPad) the share popover closes — firing BOTH this
        // sheet-dismiss path and completionWithItemsHandler — BEFORE the
        // out-of-process "Save" folder panel / "Copy" file-promise consumer
        // has actually read the file. Deleting on dismissal raced that
        // consumer: the user picked a folder and nothing landed (and pasting
        // into a mounted folder failed), intermittently — small zips
        // sometimes won the race. Exports live in per-share directories
        // under tmp/ and are swept by sweepStaleSkillExports() after 24h
        // (plus the system's own tmp purge), so nothing leaks.
        shareZipURL = nil
    }

    /// [T-mac-share-save-race] Remove skill-export tmp directories older than
    /// 24h. Called before each new export — by then any pending Save/Copy/
    /// AirDrop consumer of an old export has long finished.
    private static func sweepStaleSkillExports() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for url in entries where url.lastPathComponent.hasPrefix("skill-export-") {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if mod < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func shareSkill() {
        guard let skill else { return }
        let skillDir = store.skillDirectoryURL(for: skill.id)
        let fm = FileManager.default
        Self.sweepStaleSkillExports()
        // [T-mac-share-save-race] Unique per-export directory so consecutive
        // shares of the same skill never overwrite/delete a zip an earlier
        // share's consumer might still be reading.
        let exportDir = fm.temporaryDirectory
            .appendingPathComponent("skill-export-\(UUID().uuidString)", isDirectory: true)
        // Sanitize the name for a filesystem-safe, single-component zip name.
        let safeName = skill.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let zipName = "\(safeName.isEmpty ? "skill" : safeName).zip"
        let zipURL = exportDir.appendingPathComponent(zipName)
        do {
            try fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        } catch {
            updateError = "Failed to create zip: \(error.localizedDescription)"
            return
        }
        do {
            let coordinator = NSFileCoordinator()
            var error: NSError?
            // Surface a copy failure instead of swallowing it with `try?` — a
            // missing/empty zip is exactly what produced the empty save.
            var copyError: Error?
            coordinator.coordinate(readingItemAt: skillDir, options: [.forUploading], error: &error) { tempZipURL in
                do {
                    try FileManager.default.copyItem(at: tempZipURL, to: zipURL)
                } catch {
                    copyError = error
                }
            }
            if let error { throw error }
            if let copyError { throw copyError }
            // Verify the zip materialized and is non-empty before presenting
            // the share sheet, so we never vend an empty file.
            let attrs = try FileManager.default.attributesOfItem(atPath: zipURL.path)
            let size = (attrs[.size] as? Int64) ?? 0
            guard size > 0 else {
                throw NSError(domain: "SkillExport", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Exported zip is empty"])
            }
            shareZipURL = zipURL
        } catch {
            updateError = "Failed to create zip: \(error.localizedDescription)"
        }
    }

    private func refreshUpdatedAgo() {
        guard let skill else { updatedAgoText = ""; return }
        updatedAgoText = Self.relativeTime(skill.updatedAt)
    }

    /// [T-skill-detail-freeze][R16-skills-detail-snapshot] Load the detail's
    /// disk/DB-derived values into state. Called once on appearance and after
    /// every action that can change the files or metadata (rescan, URL/file
    /// update, rename, file save) — never from `body`.
    ///
    /// The disk half (newest mtime + the merged Library/rootfs file list) runs
    /// on a background executor; the store-derived half is read from the
    /// in-memory list here (no SQLite). The result lands as ONE assignment and a
    /// superseded generation is discarded instead of published.
    private func reloadDetailSnapshot() {
        snapshotGeneration &+= 1
        let generation = snapshotGeneration
        guard let skill else {
            snapshot = .empty
            return
        }
        let directories = store.skillSearchDirectories(for: skillId)
        // Store-derived values are cheap and synchronous; capture them now so
        // they match the body that triggered the refresh.
        let usage = store.usageFrequency(for: skillId)
        let preview = Self.bodyPreview(from: skill.body)
        let startedAt = CFAbsoluteTimeGetCurrent()
        CrashBreadcrumbs.record("skills.detail.snapshot.start",
                                detail: "id=\(CrashBreadcrumbs.hash8(skillId)) gen=\(generation)")
        Task { @MainActor in
            let disk = await Task.detached(priority: .userInitiated) {
                SkillSnapshotWorker.readDiskDetail(libraryDir: directories.library,
                                                   rootfsDir: directories.rootfs)
            }.value
            guard generation == snapshotGeneration else {
                CrashBreadcrumbs.record("skills.detail.snapshot.stale",
                                        detail: "id=\(CrashBreadcrumbs.hash8(skillId)) gen=\(generation)")
                return
            }
            let next = SkillDetailSnapshot(disk: disk, usageFrequency: usage, bodyPreview: preview)
            if next != snapshot { snapshot = next }   // ← one publish
            let ms = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())
            CrashBreadcrumbs.record("skills.detail.snapshot.end",
                                    detail: "id=\(CrashBreadcrumbs.hash8(skillId)) gen=\(generation) files=\(disk.files.count) ms=\(ms)")
        }
    }

    /// First 5 non-empty lines of the skill body (frontmatter already stripped).
    private static func bodyPreview(from body: String) -> String {
        let nonEmpty = body
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lines = Array(nonEmpty.prefix(5))
        let preview = lines.joined(separator: "\n")
        let hasMore = nonEmpty.count > 5
        return hasMore ? preview + "\n…" : preview
    }

}

// MARK: - Skill File Detail View
//
// [R19.2-skill-file-host] The file screen no longer lives here as a SwiftUI
// navigation destination. `SkillFileEditorPresenter` in
// `Views/Skills/SkillFileEditorView.swift` presents it as an independent
// full-screen `UINavigationController` (read-only paginated preview → on-demand
// editor), so no editable TextKit view is ever measured inside this List.

// MARK: - Minis Skills Browser

import WebKit

struct MinisSkillsBrowserView: View {
    @Environment(\.presentationMode) private var presentationMode
    @StateObject private var coordinator = SkillBrowserCoordinator()

    var body: some View {
        CompatNavigationStack {
            ZStack {
                SkillBrowserWebView(coordinator: coordinator)
                    .ignoresSafeArea(edges: .bottom)

                // HUD overlay
                if coordinator.hudState != .hidden {
                    VStack {
                        Spacer()
                        hudView
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        Spacer().frame(height: 60)
                    }
                    .animation(.spring(response: 0.3), value: coordinator.hudState)
                }
            }
            .navigationTitle(LKey("Minis Pro Skills"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Import This")) {
                        coordinator.importCurrentSkill()
                    }
                    .disabled(coordinator.hudState == .importing)
                }
            }
            .compatAlert(AppLocalized("Skill Already Exists"), isPresented: $coordinator.showOverwriteConfirm,
                message: AppLocalized("\"\(coordinator.pendingOverwriteName)\" is already installed. Update to the latest version?")) {

                CompatAlertAction(AppLocalized("Update"), role: .destructive) {
                    coordinator.confirmOverwrite()

                }
                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

                }
            }
        }
    }

    @ViewBuilder
    private var hudView: some View {
        HStack(spacing: 10) {
            switch coordinator.hudState {
            case .importing:
                ProgressView()
                    .compatTint(.white)
                Text(AppLocalized("Importing…"))
                    .foregroundColor(.white)
            case .success(let name):
                Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
                    .foregroundColor(.green)
                Text(AppLocalized("\(name) imported"))
                    .foregroundColor(.white)
                    .lineLimit(1)
            case .error(let msg):
                Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                    .foregroundColor(.red)
                Text(msg)
                    .foregroundColor(.white)
                    .lineLimit(2)
            case .hint(let msg):
                Image(systemName: CompatSymbol.resolve("info.circle.fill"))
                    .foregroundColor(.blue)
                Text(msg)
                    .foregroundColor(.white)
                    .lineLimit(2)
            case .hidden:
                EmptyView()
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .compatBackground(.black.opacity(0.75), in: Capsule())
    }
}

// MARK: - Skill Browser Coordinator

@MainActor
private class SkillBrowserCoordinator: ObservableObject {
    enum HUDState: Equatable {
        case hidden, importing, success(String), error(String), hint(String)
    }

    @Published var currentURL: URL?
    @Published var hudState: HUDState = .hidden
    @Published var showOverwriteConfirm = false
    var pendingImportURL: String = ""
    var pendingImportContent: String = ""
    var pendingOverwriteName: String = ""

    func updateURL(_ url: URL?) {
        currentURL = url
    }

    private func isSkillDirectoryURL(_ url: URL) -> Bool {
        let s = url.absoluteString
        guard s.contains("github.com") else { return true } // Non-GitHub, let it try
        if s.hasSuffix("SKILL.md") { return true }
        // Must contain /tree/ or /blob/ with a path after the branch name
        let pattern = #"github\.com/[^/]+/[^/]+/(tree|blob)/[^/]+/.+"#
        if s.range(of: pattern, options: .regularExpression) != nil { return true }
        // Reject known non-skill pages
        let nonSkill = ["/issues", "/pulls", "/pull/", "/actions", "/settings", "/wiki"]
        if nonSkill.contains(where: { s.contains($0) }) { return false }
        return false
    }

    func importCurrentSkill() {
        guard let url = currentURL else { return }
        let urlString = url.absoluteString

        // Check if URL points to a specific skill directory
        if !isSkillDirectoryURL(url) {
            hudState = .hint(AppLocalized("Select a skill folder first"))
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .hint = hudState { hudState = .hidden }
            }
            return
        }

        hudState = .importing

        Task {
            do {
                // Download and parse first to get the real skill name
                let preflight = try await SkillStore.shared.preflightGitHubImport(urlString: urlString)

                // Check if skill already exists
                if SkillStore.shared.skills.contains(where: { $0.id == preflight.id }) {
                    hudState = .hidden
                    pendingImportURL = urlString
                    pendingImportContent = preflight.content
                    pendingOverwriteName = preflight.name
                    showOverwriteConfirm = true
                    return
                }

                // No conflict — import directly
                let skill = try await SkillStore.shared.commitGitHubImport(urlString: urlString, content: preflight.content)
                hudState = .success(skill.name)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .success = hudState { hudState = .hidden }
            } catch {
                hudState = .error(error.localizedDescription)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if case .error = hudState { hudState = .hidden }
            }
        }
    }

    func confirmOverwrite() {
        hudState = .importing
        Task {
            do {
                let skill = try await SkillStore.shared.commitGitHubImport(urlString: pendingImportURL, content: pendingImportContent)
                hudState = .success(skill.name)
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if case .success = hudState { hudState = .hidden }
            } catch {
                hudState = .error(error.localizedDescription)
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if case .error = hudState { hudState = .hidden }
            }
        }
    }
}

// MARK: - WKWebView Wrapper

private struct SkillBrowserWebView: UIViewRepresentable {
    let coordinator: SkillBrowserCoordinator

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Use mobile UA so GitHub serves mobile-friendly pages with standard URL routing
        config.applicationNameForUserAgent = "MinisApp Mobile Safari"
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        webView.allowsBackForwardNavigationGestures = true
        // KVO to track URL changes (GitHub SPA uses pushState)
        context.coordinator.observe(webView)
        if let url = URL(string: "https://github.com/OpenMinis/MinisSkills") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> WebViewDelegate {
        WebViewDelegate(coordinator: coordinator)
    }

    class WebViewDelegate: NSObject {
        let coordinator: SkillBrowserCoordinator
        private var urlObservation: NSKeyValueObservation?

        init(coordinator: SkillBrowserCoordinator) {
            self.coordinator = coordinator
        }

        func observe(_ webView: WKWebView) {
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.coordinator.updateURL(wv.url)
                }
            }
        }
    }
}

// MARK: - File Activity Item Source

/// Vends a local file (e.g. an exported skill `.zip`) to the share sheet with
/// its concrete file URL **and** UTI declared up front.
///
/// Passing a bare `URL` to `UIActivityViewController` makes "Save to Files" on
/// iPad try to fetch the file through a file-provider domain — which fails for
/// an app-`tmp/` URL (`error fetching file provider domain … (null)`), and the
/// archive UTI isn't handled by the pasteboard fallback (`CopyToPasteboard:
/// Not handling archive UTI`), so the picker saved an empty file. Declaring the
/// item as a file with `dataTypeIdentifierForActivityType` = the file's UTI
/// (`public.zip`) lets the document picker copy the real bytes to the chosen
/// destination. [T-ios-ipad-skill-export-file-empty-save]
private final class FileActivityItemSource: NSObject, UIActivityItemSource {
    private let fileURL: URL
    private let typeIdentifier: String

    init(fileURL: URL) {
        self.fileURL = fileURL
        // Resolve a concrete UTI from the extension; fall back to public.zip
        // (skill exports are always zip archives) then public.data.
        let ext = fileURL.pathExtension
        let resolved = UTType(filenameExtension: ext)
            ?? (ext.lowercased() == "skill" ? UTType.zip : nil)
            ?? UTType.zip
        self.typeIdentifier = resolved.identifier
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        fileURL
    }

    func activityViewController(_ controller: UIActivityViewController,
                                dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        typeIdentifier
    }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        fileURL.lastPathComponent
    }
}

// MARK: - Activity View (UIActivityViewController wrapper)

private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    var onDismiss: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Wrap file URLs in a FileActivityItemSource so "Save to Files" gets a
        // declared UTI and copies the real bytes (fixes empty saves on iPad).
        let items: [Any] = activityItems.map { item in
            if let url = item as? URL, url.isFileURL {
                return FileActivityItemSource(fileURL: url)
            }
            return item
        }
        let controller = MinisSharePolicy.controller(items: items)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onDismiss?()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
