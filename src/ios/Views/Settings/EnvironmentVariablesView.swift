import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct EnvironmentVariablesView: View {
    @StateObject private var store = EnvVarStore.shared
    @StateObject private var privacy = EnvVarPrivacyStore.shared
    /// [T-envvar-disable] Which variables are switched off (kept, not injected).
    @StateObject private var disabledVars = EnvVarDisabledStore.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var editingEntry: EnvVarEntry?
    @State private var revealedKeys: Set<String> = []
    @State private var copiedId: String?
    @State private var prefillKey = ""
    @State private var prefillValue = ""
    @State private var prefillNote = ""
    /// [T-envvar-disable] A `create_key` deep link for a name that already
    /// exists opens that variable's editor; these carry the link's value (if
    /// any) and whether to call out its "Enabled" switch (it is off).
    @State private var deepLinkValue: String?
    @State private var highlightEnabledFor: String?
    // R19.3: Minis Bot-compatible import/paste/preview flow.
    @State private var pendingImport: PendingEnvImport?
    @State private var showImportFilePicker = false
    @State private var lastImportSummary: EnvVarImportSummary?
    @State private var importAlert: EnvVarImportAlert?
    // R19.4: Minis Bot-compatible export sheet.
    @State private var showingExportSheet = false
    @State private var exportEntries: [EnvVarExportEntry] = []

    private var filteredEntries: [EnvVarEntry] {
        if searchText.isEmpty {
            return store.entries
        }
        return store.entries.filter { $0.key.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        // [T-envvar-search-inline] The search field is a plain row pinned above
        // the list — deliberately NOT the compat searchable modifier, whose
        // iOS 15+ native `navigationBarDrawer` slides a translucent material
        // bar down over the first row ("Privacy Mode") for a frame while the
        // page is pushed. An in-page `UISearchBar` is already at its final
        // position on the first frame, so the transition never shows a
        // shadow/veil over the toggle.
        VStack(spacing: 0) {
            Compat14SearchBar(text: $searchText, prompt: AppLocalized("Filter by name"))
                .frame(height: 44)
                .padding(.horizontal, 8)
                .background(Color(UIColor.systemGroupedBackground))

            List {
                Section {
                    Toggle(AppLocalized("Privacy Mode"), isOn: $privacy.enabled)
                } footer: {
                    Text(AppLocalized("When enabled, any environment variable value that appears in shell-execute output is replaced with a masked form (e.g. `sk-1********ajhks`) before reaching the model. Values shorter than 8 characters become all `*`. The user-visible output in chat is unchanged."))
                }

                if store.entries.isEmpty {
                    Section {
                        VStack(spacing: 8) {
                            Image(systemName: CompatSymbol.resolve("terminal"))
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text(AppLocalized("No Environment Variables"))
                                .font(.headline)
                            Text(AppLocalized("Add variables like API keys or tokens that will be available in the shell environment."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                } else {
                    Section {
                        ForEach(filteredEntries) { entry in
                            envVarRow(entry)
                        }
                        .onDelete(perform: deleteEntries)
                    } footer: {
                        Text(AppLocalized("Turn a variable off to keep its value but stop injecting it into the shell. Nothing is deleted."))
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
        .navigationTitle(LKey("Environment Variables"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                HStack(spacing: 18) {
                    Button {
                        showingAddSheet = true
                    } label: {
                        Image(systemName: CompatSymbol.resolve("plus"))
                    }
                    .accessibilityLabel(AppLocalized("Add Variable"))
                    Menu {
                        Button {
                            importFromClipboard()
                        } label: {
                            Label(AppLocalized("Paste"), systemImage: "doc.on.clipboard")
                        }
                        Button {
                            showImportFilePicker = true
                        } label: {
                            Label(AppLocalized("Choose File…"), systemImage: "doc")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                    }
                    .accessibilityLabel(AppLocalized("Import Variables"))
                    Button {
                        // Every entry is exported, disabled ones included: the
                        // on/off switch is a per-device preference, not part of
                        // the Bot v1 file format.
                        exportEntries = store.entries.map { entry in
                            EnvVarExportEntry(key: entry.key,
                                              value: store.value(forKey: entry.key) ?? "",
                                              note: entry.note)
                        }
                        showingExportSheet = true
                    } label: {
                        Image(systemName: CompatSymbol.resolve("square.and.arrow.up"))
                    }
                    .accessibilityLabel(AppLocalized("Export Variables"))
                }
            }
        }
        .fileImporter(isPresented: $showImportFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: false,
                      onCompletion: handleImportFileSelection)
        .sheet(item: $pendingImport, onDismiss: {
            guard let summary = lastImportSummary else { return }
            lastImportSummary = nil
            importAlert = EnvVarImportAlert(
                title: AppLocalized("Import Variables"),
                message: String(format: AppLocalized("Imported: %@ added, %@ overwritten, %@ skipped"),
                                "\(summary.added)", "\(summary.overwritten)", "\(summary.skipped)"))
        }) { pending in
            EnvVarImportSheet(text: pending.text, existingKeys: Set(store.entries.map(\.key))) { rows in
                let summary = applyEnvImport(rows)
                lastImportSummary = summary
                return summary
            }
        }
        .alert(item: $importAlert) { item in
            Alert(title: Text(item.title), message: Text(item.message),
                  dismissButton: .default(Text(AppLocalized("OK"))))
        }
        .sheet(isPresented: $showingAddSheet) {
            EnvVarFormSheet(mode: .add, initialKey: prefillKey, initialValue: prefillValue, initialNote: prefillNote) { key, value, note, _ in
                store.add(key: key, value: value, note: note)
            }
            .onDisappear {
                prefillKey = ""
                prefillValue = ""
                prefillNote = ""
            }
        }
        .sheet(isPresented: $showingExportSheet) {
            EnvVarExportSheet(entries: exportEntries)
        }
        .onAppear {
            if let pending = deepLink.pendingEnvVarCreate {
                let normalizedKey = pending.key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                deepLink.pendingEnvVarCreate = nil
                if let existing = store.entries.first(where: { $0.key == normalizedKey }) {
                    // [T-envvar-disable] Open the existing variable's editor
                    // instead of writing to it: the user sees (and decides
                    // about) its current value and its Enabled switch. Saving
                    // never turns a disabled variable back on by itself.
                    deepLinkValue = pending.value.isEmpty ? nil : pending.value
                    highlightEnabledFor = store.isEnabled(id: existing.id) ? nil : existing.id
                    editingEntry = existing
                } else {
                    prefillKey = pending.key
                    prefillValue = pending.value
                    prefillNote = pending.note
                    showingAddSheet = true
                }
            }
        }
        .sheet(item: $editingEntry) { entry in
            EnvVarFormSheet(
                mode: .edit,
                initialKey: entry.key,
                initialValue: deepLinkValue ?? store.value(forKey: entry.key) ?? "",
                initialNote: entry.note,
                initialEnabled: store.isEnabled(id: entry.id),
                highlightEnabled: highlightEnabledFor == entry.id,
                onSave: { key, value, note, enabled in
                    store.update(id: entry.id, key: key, value: value, note: note)
                    if let enabled { store.setEnabled(id: entry.id, enabled) }
                },
                onDelete: {
                    store.delete(id: entry.id)
                }
            )
            .onDisappear {
                deepLinkValue = nil
                highlightEnabledFor = nil
            }
        }
    }

    @ViewBuilder
    private func envVarRow(_ entry: EnvVarEntry) -> some View {
        let isRevealed = revealedKeys.contains(entry.id)
        let currentValue = store.value(forKey: entry.key) ?? ""
        // [T-envvar-disable]
        let isEnabled = store.isEnabled(id: entry.id)
        let isDuplicate = store.duplicateKeys.contains(entry.key)

        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.key)
                        .font(.system(.body, design: .monospaced))
                        .bold()
                        .foregroundColor(isEnabled ? .primary : .secondary)
                    if !isEnabled {
                        // Own key, not the shared "Disabled": zh-Hans reads 已禁用
                        // here (matching Android), while other screens keep 已停用.
                        EnvVarBadge(text: AppLocalized("Disabled (environment variable)"), color: .secondary)
                    }
                    if isDuplicate {
                        EnvVarBadge(text: AppLocalized("Duplicate name"), color: .orange)
                    }
                }
                Text(isRevealed ? currentValue : String(repeating: "\u{2022}", count: min(currentValue.count, 20)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    // [T-shortcut-envvar] Shortcut-stored values can be long,
                    // multi-line text; keep the row compact when revealed.
                    .lineLimit(6)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                // [T-envvar-disable] Value stays in the keychain; the switch only
                // stops it being exported into the shell environment.
                Toggle(AppLocalized(""), isOn: Binding(
                    get: { !disabledVars.isDisabled(entry.key) },
                    set: { disabledVars.setDisabled(!$0, for: entry.key) }
                ))
                .labelsHidden()
                .accessibilityLabel(LKey("Enable this variable"))

                Button {
                    if isRevealed {
                        revealedKeys.remove(entry.id)
                    } else {
                        revealedKeys.insert(entry.id)
                    }
                } label: {
                    Image(systemName: CompatSymbol.resolve(isRevealed ? "eye.slash" : "eye"))
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = "\(entry.key)=\(currentValue)"
                    withAnimation { copiedId = entry.id }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { if copiedId == entry.id { copiedId = nil } }
                    }
                } label: {
                    Image(systemName: CompatSymbol.resolve(copiedId == entry.id ? "checkmark" : "doc.on.clipboard"))
                        .font(.system(size: 13))
                        .foregroundColor(copiedId == entry.id ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .opacity(isEnabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture {
            editingEntry = entry
        }
        // [T-envvar-disable] Swiping left shows Delete and, beside it,
        // Disable / Enable. Declaring swipeActions replaces the implicit
        // onDelete swipe, so Delete is listed here (first = full swipe, as
        // before).
        .compatSwipeActions(edge: .trailing, allowsFullSwipe: true) {

            CompatSwipeAction(AppLocalized("Delete"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                store.delete(id: entry.id)
            }
            CompatSwipeAction(isEnabled ? AppLocalized("Disable") : AppLocalized("Enable"), systemImage: CompatSymbol.resolve(isEnabled ? "pause.circle" : "play.circle"), tint: isEnabled ? .gray : .green) {
                store.setEnabled(id: entry.id, !isEnabled)
            }
        }
    }

    private func deleteEntries(at offsets: IndexSet) {
        let entriesToDelete = offsets.map { filteredEntries[$0] }
        for entry in entriesToDelete {
            store.delete(id: entry.id)
        }
    }

    // MARK: - R19.3 Import (Minis Bot parity)

    /// Top-bar Import menu → Paste: the clipboard text is previewed first; the
    /// user explicitly confirms the parsed rows in EnvVarImportSheet.
    private func importFromClipboard() {
        let text = UIPasteboard.general.string ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                            message: AppLocalized("There is no text to import."))
            return
        }
        pendingImport = PendingEnvImport(text: text, fromFile: false)
    }

    /// Top-bar Import menu → Choose File…: reads at most the parser's ceiling
    /// (+1 byte to detect an oversized file), honours the security-scoped URL
    /// and then opens the same preview sheet as Paste.
    private func handleImportFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                                message: error.localizedDescription)
            }
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: EnvVarImportParser.maxTextBytes + 1) ?? Data()
                guard data.count <= EnvVarImportParser.maxTextBytes else {
                    importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                                    message: AppLocalized("The file is too large."))
                    return
                }
                guard let text = String(data: data, encoding: .utf8) else {
                    importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                                    message: AppLocalized("No variables found. Use one KEY=VALUE per line, or a JSON object."))
                    return
                }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                                    message: AppLocalized("There is no text to import."))
                    return
                }
                // Let the document picker finish dismissing before presenting
                // the preview sheet from the same view.
                let imported = PendingEnvImport(text: text, fromFile: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    pendingImport = imported
                }
            } catch {
                importAlert = EnvVarImportAlert(title: AppLocalized("Cannot Import"),
                                                message: error.localizedDescription)
            }
        }
    }

    /// Existing names are overwritten in place (same entry id), so their note
    /// and enabled/disabled state survive; new names use the normal Store.add
    /// path (Keychain → list → dirty markers). Invalid rows are never written.
    private func applyEnvImport(_ rows: [EnvVarImportCandidate]) -> EnvVarImportSummary {
        var added = 0, overwritten = 0, skipped = 0
        for row in rows {
            guard row.isValid else { skipped += 1; continue }
            if let existing = store.entries.first(where: { $0.key == row.key }) {
                store.update(id: existing.id, key: existing.key, value: row.value, note: nil)
                overwritten += 1
            } else {
                let before = store.entries.count
                store.add(key: row.key, value: row.value, note: row.note ?? "")
                if store.entries.count > before { added += 1 } else { skipped += 1 }
            }
        }
        return EnvVarImportSummary(added: added, overwritten: overwritten, skipped: skipped)
    }
}

// MARK: - Form Sheet

private struct EnvVarFormSheet: View {
    enum Mode { case add, edit }

    let mode: Mode
    var initialKey: String = ""
    var initialValue: String = ""
    var initialNote: String = ""
    /// [T-envvar-disable] nil in add mode (a new variable starts enabled).
    var initialEnabled: Bool? = nil
    /// Call out the switch (a deep link landed on a disabled variable).
    var highlightEnabled: Bool = false
    /// key, value, note, enabled (nil in add mode).
    let onSave: (String, String, String, Bool?) -> Void
    var onDelete: (() -> Void)? = nil

    @Environment(\.presentationMode) private var presentationMode
    @State private var key = ""
    @State private var value = ""
    @State private var note = ""
    @State private var enabled = true
    @State private var showingDeleteConfirm = false
    @State private var focusedField: Field?

    private enum Field: Hashable { case key, value, note }

    private var isValid: Bool {
        EnvVarStore.isValidKey(key)
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    TextField(AppLocalized("NAME"), text: Binding(
                        get: { key },
                        set: { key = $0.uppercased() }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .compat14TextInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .compat14Focused(Compat14FocusBinding.isFocused($focusedField, equals: .key))
                    .compat14SubmitLabel(.next)
                    .compat14OnSubmit { focusedField = .value }
                } header: {
                    Text(AppLocalized("Name"))
                } footer: {
                    if !key.isEmpty && !isValid {
                        Text(AppLocalized("Must start with a letter and contain only letters, digits, and underscores."))
                            .foregroundColor(.red)
                    }
                }

                Section(header: Text(AppLocalized("Value"))) {
                    if EnvVarStore.isShortcutKey(key) {
                        // [T-shortcut-envvar] Shortcut-stored text (an SMS, a
                        // note) can span lines; a single-line field would
                        // flatten it on save.
                        TextField(AppLocalized("Value"), text: $value)
                            .lineLimit(8)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .compat14Focused(Compat14FocusBinding.isFocused($focusedField, equals: .value))
                    } else {
                        TextField(AppLocalized("Value"), text: $value)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .compat14Focused(Compat14FocusBinding.isFocused($focusedField, equals: .value))
                            .compat14SubmitLabel(.next)
                            .compat14OnSubmit { focusedField = .note }
                    }
                }

                Section(header: Text(LKey("Note"))) {
                    ZStack(alignment: .topLeading) {
                        if note.isEmpty {
                            Text(AppLocalized("Describe what this variable is for (optional)"))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $note)
                            .frame(minHeight: 80)
                            .compat14Focused(Compat14FocusBinding.isFocused($focusedField, equals: .note))
                            .compat14ScrollContentBackground(.hidden)
                    }
                }

                if mode == .edit, initialEnabled != nil {
                    Section {
                        Toggle(AppLocalized("Enabled"), isOn: $enabled)
                            .listRowBackground(highlightEnabled && !enabled
                                               ? Color.orange.opacity(0.18) : nil)
                    }
                }

                if mode == .edit, onDelete != nil {
                    Section {
                        CompatRoleButton(.destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label {
                                Text(AppLocalized("Delete Variable"))
                            } icon: {
                                Image(systemName: CompatSymbol.resolve("trash.fill"))
                                    .font(.system(size: 16))
                                    .foregroundColor(.primary)
                                    .frame(width: 25, height: 25)
                            }
                        }
                    }
                }
            }
            .navigationTitle(AppLocalized(key: mode == .add ? "Add Variable" : "Edit Variable"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized(key: mode == .add ? "Add" : "Save")) {
                        onSave(key, value, note.trimmingCharacters(in: .whitespacesAndNewlines),
                               initialEnabled == nil ? nil : enabled)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(!isValid)
                }
            }
        }
        .compatDetents([.medium, .large])
        .compatAlert(
            AppLocalized("Delete this variable?"),
            isPresented: $showingDeleteConfirm) {

            CompatAlertAction(AppLocalized("Delete"), role: .destructive) {
                onDelete?()
                presentationMode.wrappedValue.dismiss()

            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
        }
        .onAppear {
            key = initialKey
            value = initialValue
            note = initialNote
            enabled = initialEnabled ?? true
        }
        // Use .task instead of onAppear+DispatchQueue: the wait is cancellable
        // (sheet dismissed mid-animation cancels cleanly) and we can resign any
        // existing first responder in the parent view tree first — otherwise
        // the chat input / iSH terminal can keep firstResponder and iOS
        // suppresses the sheet's keyboard intermittently.
        .compatTask {
            // Resign any first responder owned by the presenting view tree so
            // UIKit doesn't hand the keyboard back to it when the sheet's
            // TextField asks for focus.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil
            )
            // Wait for the sheet's present/detent animation to settle before
            // requesting focus. 0.45s covers both .medium and .large detents
            // on slower devices; if the sheet is dismissed sooner, .task is
            // cancelled and focus is never set.
            try? await Task.sleep(nanoseconds: 450_000_000)
            if mode == .add {
                focusedField = .key
            }
        }
    }
}

/// [T-envvar-disable] Small capsule tag on a variable row.
private struct EnvVarBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .compatBackground(color.opacity(0.15), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - R19.3 Import (Minis Bot parity)

private struct PendingEnvImport: Identifiable {
    let id = UUID()
    let text: String
    let fromFile: Bool
}

private struct EnvVarImportAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private struct EnvVarImportSummary: Equatable {
    let added: Int
    let overwritten: Int
    let skipped: Int
}

/// Preview and confirm an imported `.env` / JSON document. Values are shown
/// masked (the list already has an explicit eye toggle); nothing is persisted
/// until the user taps Import. Valid rows are de-duplicated by the parser;
/// invalid rows stay visible under "Some variables were not imported:".
private struct EnvVarImportSheet: View {
    let text: String
    let existingKeys: Set<String>
    let onImport: ([EnvVarImportCandidate]) -> EnvVarImportSummary

    @Environment(\.presentationMode) private var presentationMode
    @State private var rows: [EnvVarImportCandidate] = []
    @State private var parseMessage: String?
    @State private var didParse = false

    private var validRows: [EnvVarImportCandidate] { rows.filter(\.isValid) }
    private var invalidRows: [EnvVarImportCandidate] { rows.filter { !$0.isValid } }

    var body: some View {
        NavigationView {
            List {
                if let parseMessage {
                    Section {
                        Text(parseMessage)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !validRows.isEmpty {
                    Section {
                        ForEach(Array(validRows.enumerated()), id: \.offset) { _, row in
                            importRow(row)
                        }
                    } footer: {
                        Text(AppLocalized("Overwriting keeps each variable's note and its on/off switch."))
                    }
                }
                if !invalidRows.isEmpty {
                    Section(header: Text(AppLocalized("Some variables were not imported:"))) {
                        ForEach(Array(invalidRows.enumerated()), id: \.offset) { _, row in
                            importRow(row)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(AppLocalized("Import Variables"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button {
                        _ = onImport(rows)
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        Text(validRows.isEmpty
                             ? AppLocalized("Import")
                             : String(format: AppLocalized("Import %lld Variable(s)"), Int64(validRows.count)))
                    }
                    .disabled(validRows.isEmpty)
                }
            }
            .onAppear {
                guard !didParse else { return }
                didParse = true
                parse()
            }
        }
        .navigationViewStyle(.stack)
    }

    private func importRow(_ row: EnvVarImportCandidate) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(row.key)
                    .font(.system(.body, design: .monospaced))
                    .bold()
                    .lineLimit(1)
                if row.isValid {
                    EnvVarBadge(text: row.existing ? AppLocalized("Overwrite") : AppLocalized("New"),
                                color: row.existing ? .orange : .green)
                } else {
                    EnvVarBadge(text: row.issue == .invalidName ? AppLocalized("Invalid name") : AppLocalized("Invalid value"),
                                color: .red)
                }
                Spacer(minLength: 0)
            }
            if row.isValid {
                Text(String(repeating: "•", count: min(max(row.value.count, 4), 16)))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if let note = row.note, !note.isEmpty {
                    Text(note)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
    }

    private func parse() {
        do {
            rows = try EnvVarImportParser.parse(text, existingKeys: existingKeys)
            parseMessage = rows.isEmpty ? AppLocalized("No variables found. Use one KEY=VALUE per line, or a JSON object.") : nil
        } catch let error as EnvVarImportParseError {
            rows = []
            switch error {
            case .emptyText:
                parseMessage = AppLocalized("There is no text to import.")
            case .tooMany:
                parseMessage = AppLocalized("The file has more than 500 variables.")
            case .noVariables:
                parseMessage = AppLocalized("No variables found. Use one KEY=VALUE per line, or a JSON object.")
            }
        } catch {
            rows = []
            parseMessage = error.localizedDescription
        }
    }
}

// MARK: - R19.4 Export (Minis Bot parity)

/// In-memory document handed to the system file exporter. Nothing is staged in
/// the app container: the user picks the destination, so the agent's shell
/// cannot read an exported secret file there (Bot import-spec.md §8).
private struct EnvVarExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }

    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

private enum EnvVarExportDestination {
    case clipboard
    case file
}

private struct EnvVarExportRequest {
    let id = UUID()
    let mode: EnvVarExportMode
    let destination: EnvVarExportDestination
}

private struct EnvVarExportResult: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let dismissSheet: Bool
}

private enum EnvVarExportAlert: Identifiable {
    case confirm(EnvVarExportRequest)
    case result(EnvVarExportResult)

    var id: UUID {
        switch self {
        case .confirm(let request): return request.id
        case .result(let result): return result.id
        }
    }
}

/// Preview the Bot v1 export: pick base64 (default), plain or template, then
/// copy to the expiring clipboard or save a `minis.env` file through the system
/// file exporter. Base64 and plain both carry usable secrets and ask for an
/// explicit confirmation naming the count; template carries no values.
/// Disabled variables are included in every mode; their on/off switch is not.
private struct EnvVarExportSheet: View {
    let entries: [EnvVarExportEntry]

    @Environment(\.presentationMode) private var presentationMode
    @State private var mode: EnvVarExportMode = .base64
    @State private var activeAlert: EnvVarExportAlert?
    @State private var document: EnvVarExportDocument?
    @State private var showingSavePanel = false

    private var isEmpty: Bool { entries.isEmpty }
    private var usableSecrets: Int { EnvVarExport.usableSecretCount(entries) }

    private var countMessage: String {
        if isEmpty { return AppLocalized("No variables to export.") }
        return String(format: AppLocalized("%lld variables will be exported."), Int64(entries.count))
    }

    private func modeTitle(_ mode: EnvVarExportMode) -> String {
        switch mode {
        case .base64: return AppLocalized("base64 (Default)")
        // Bot iOS 1.17 uses the existing "Plain Text" localization for this row.
        case .plain: return AppLocalized("Plain Text")
        case .template: return AppLocalized("Template")
        }
    }

    private var modeFooter: String {
        switch mode {
        case .base64:
            return AppLocalized("Every value base64-encoded, so line breaks and spaces survive a move to another Minis. Encoded, not encrypted.")
        case .plain:
            return AppLocalized("Simple values as plain text for docker, dotenv or source; values with spaces, line breaks or symbols stay base64-encoded.")
        case .template:
            return AppLocalized("Names and notes only, no values. Nothing secret leaves the device.")
        }
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(countMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Section {
                    ForEach(EnvVarExportMode.allCases, id: \.self) { option in
                        Button {
                            mode = option
                        } label: {
                            HStack {
                                Text(modeTitle(option))
                                    .foregroundColor(.primary)
                                Spacer()
                                if option == mode {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.accentColor)
                                }
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                        .accessibilityAddTraits(option == mode ? [.isSelected] : [])
                    }
                } header: {
                    Text(AppLocalized("Format"))
                } footer: {
                    Text(modeFooter)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Button {
                        request(.clipboard)
                    } label: {
                        Label(AppLocalized("Copy to Clipboard"), systemImage: "doc.on.doc")
                    }
                    .disabled(isEmpty)
                    Button {
                        request(.file)
                    } label: {
                        Label(AppLocalized("Save to File"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(isEmpty)
                } footer: {
                    Text(AppLocalized("The clipboard copy stays on this device and is cleared after 2 minutes."))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(AppLocalized("Export Variables"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirm(let request):
                return Alert(
                    title: Text(AppLocalized("Export Usable Secrets?")),
                    message: Text(confirmationMessage(for: request)),
                    primaryButton: .destructive(Text(AppLocalized("Export"))) {
                        perform(request)
                    },
                    secondaryButton: .cancel(Text(AppLocalized("Cancel")))
                )
            case .result(let result):
                return Alert(
                    title: Text(result.title),
                    message: Text(result.message),
                    dismissButton: .default(Text(AppLocalized("OK"))) {
                        if result.dismissSheet { presentationMode.wrappedValue.dismiss() }
                    }
                )
            }
        }
        .fileExporter(isPresented: $showingSavePanel, document: document, contentType: .plainText,
                      defaultFilename: EnvVarExport.defaultFileName) { result in
            handleFileExport(result)
        }
    }

    private func request(_ destination: EnvVarExportDestination) {
        let request = EnvVarExportRequest(mode: mode, destination: destination)
        if mode.carriesSecrets {
            activeAlert = .confirm(request)
        } else {
            perform(request)
        }
    }

    private func confirmationMessage(for request: EnvVarExportRequest) -> String {
        switch request.mode {
        case .base64:
            return String(format: AppLocalized("The file contains %lld usable secrets. base64 is only an encoding, not encryption: anyone can decode it."),
                          Int64(usableSecrets))
        case .plain:
            // Bot's Android v1.16 wording (the iOS 1.17 binary only ships the
            // base64-worded warning); plain text is readable without any decode.
            return String(format: AppLocalized("The export contains %lld usable secrets in plain text: anyone with the file or clipboard can read them directly."),
                          Int64(usableSecrets))
        case .template:
            return ""
        }
    }

    /// Builds the whole export in memory; the system file exporter asks the
    /// user where to put it. Clipboard copies expire after two minutes and are
    /// cleared only while they are still the clip this sheet placed. Never log
    /// the text or a value.
    private func perform(_ request: EnvVarExportRequest) {
        let text = EnvVarExport.serialize(entries, mode: request.mode)
        switch request.destination {
        case .clipboard:
            copyToClipboard(text)
            let message = String(format: AppLocalized("Copied %lld variables. The clipboard clears in 2 minutes."),
                                 Int64(entries.count))
            activeAlert = .result(EnvVarExportResult(title: AppLocalized("Export Variables"),
                                                      message: message,
                                                      dismissSheet: true))
        case .file:
            document = EnvVarExportDocument(text: text)
            showingSavePanel = true
        }
    }

    private func copyToClipboard(_ text: String) {
        let pasteboard = UIPasteboard.general
        let expiration = Date().addingTimeInterval(EnvVarExport.clipboardClearSeconds)
        pasteboard.setItems([[UIPasteboard.typeAutomatic: text]],
                            options: [UIPasteboard.OptionsKey.expirationDate: expiration])
        DispatchQueue.main.asyncAfter(deadline: .now() + EnvVarExport.clipboardClearSeconds) {
            // Only clear if the user has not copied something else meanwhile.
            if UIPasteboard.general.string == text {
                UIPasteboard.general.string = ""
            }
        }
    }

    private func handleFileExport(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            let message = String(format: AppLocalized("Exported %lld variables."), Int64(entries.count))
            activeAlert = .result(EnvVarExportResult(title: AppLocalized("Export Variables"),
                                                      message: message,
                                                      dismissSheet: true))
        case .failure(let error):
            if (error as NSError).code == NSUserCancelledError { return }
            activeAlert = .result(EnvVarExportResult(title: AppLocalized("Export Failed"),
                                                      message: error.localizedDescription,
                                                      dismissSheet: false))
        }
    }
}
