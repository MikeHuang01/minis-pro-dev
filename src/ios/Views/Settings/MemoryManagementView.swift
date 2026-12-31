//
//  MemoryManagementView.swift
//  MinisApp
//
//  Settings-level memory management: unified file list with edit/delete.
//

import SwiftUI

struct MemoryManagementView: View {
    @State private var memoryFiles: [MemoryFileItem] = []
    @State private var refresh = 0
    @State private var deleting: Set<String> = []
    @State private var pendingDelete: MemoryFileItem?
    @State private var deletionError: String?
    @State private var forceSyncToast: String?
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    /// Device-wide gate. It does not rewrite any stored chat preference.
    @AppStorage("memory.global.enabled") private var memoryGlobalEnabled: Bool = true
    @State private var excludedFiles = MemoryInjectionPolicy.disabledFileNames()

    var body: some View {
        let displayedFiles = memoryFiles
        List {
            Section {
                Toggle(AppLocalized("settings_memory_global_enabled"), isOn: $memoryGlobalEnabled)
            } footer: {
                Text(AppLocalized("settings_memory_global_enabled_footer"))
            }

            ForEach(displayedFiles) { file in
                HStack(spacing: 8) {
                    NavigationLink {
                        MemoryFileEditView(fileName: file.name, isGlobal: file.isGlobal)
                    } label: {
                        fileLabel(file)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if file.name != MemoryInjectionPolicy.soulFileName {
                        Toggle(AppLocalized("Inject into system prompt"), isOn: Binding(
                            get: { !excludedFiles.contains(file.name) },
                            set: { on in
                                MemoryInjectionPolicy.setInjectionEnabled(on, fileName: file.name)
                                excludedFiles = MemoryInjectionPolicy.disabledFileNames()
                            }))
                            .labelsHidden().fixedSize()
                            .disabled(!memoryGlobalEnabled)
                            .accessibilityLabel(Text(file.name))
                    } else {
                        // SOUL is controlled by personality settings. Reserve the
                        // native switch width without adding another control.
                        Toggle("", isOn: .constant(false))
                            .labelsHidden().fixedSize().hidden()
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .deleteDisabled(!file.canDelete || deleting.contains(file.name))
                .task(id: refresh) {
                    let revision = refresh
                    let name = file.name
                    let work = Task.detached(priority: .utility) { Self.preview(name: name) }
                    let preview = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                    guard !Task.isCancelled, revision == refresh, !deleting.contains(name),
                          let index = memoryFiles.firstIndex(where: { $0.name == name }) else { return }
                    memoryFiles[index].preview = preview
                }
            }
            .onDelete { offsets in
                guard offsets.count == 1, let index = offsets.first,
                      displayedFiles.indices.contains(index) else { return }
                let file = displayedFiles[index]
                guard file.canDelete, !deleting.contains(file.name) else { return }
                pendingDelete = file
            }
        }
        .alert(R20UIStrings.text("删除记忆文件？", "Delete memory file?"),
               isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
               presenting: pendingDelete) { file in
            Button(AppLocalized("Delete"), role: .destructive) { deleteFile(file) }
            Button(AppLocalized("Cancel"), role: .cancel) { }
        } message: { file in
            Text(file.name + "\n" + R20UIStrings.text("此操作无法撤销。", "This action cannot be undone."))
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Memory"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // The iOS 17 check lives in `showsForceSync`, not here: an
            // `if #available` inside a ToolbarContentBuilder needs
            // buildLimitedAvailability, which the Xcode 27.1 SDK marks iOS
            // 17.5+, so it no longer compiles for the 16.0 target.
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                if showsForceSync {
                    Menu {
                        Button {
                            if #available(iOS 17.0, *) {
                                Task { await forceSyncMemory() }
                            }
                        } label: {
                            Label(LKey("Force iCloud Sync"),
                                  systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath.icloud"))
                        }
                    } label: {
                        Image(systemName: CompatSymbol.resolve("ellipsis.circle"))
                    }
                }
            }
        }
        .overlay(Group {
            if let msg = forceSyncToast {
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
        .animation(.spring(response: 0.3), value: forceSyncToast)
        .onAppear {
            excludedFiles = MemoryInjectionPolicy.disabledFileNames()
        }
        .onReceive(NotificationCenter.default.publisher(for: .memoryFilesDidChange)) { _ in
            refresh &+= 1
        }
        .task(id: refresh) {
            let revision = refresh
            if revision != 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .utility) { Self.scanFiles() }
            let files = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, revision == refresh else { return }
            let previews = Dictionary(uniqueKeysWithValues: memoryFiles.map { ($0.name, $0.preview) })
            memoryFiles = files.map { item in
                var item = item
                item.preview = previews[item.name] ?? ""
                return item
            }
        }
        .alert(R20UIStrings.text("无法删除记忆文件", "Could not delete memory file"),
               isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button(AppLocalized("OK"), role: .cancel) { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
    }

    /// Leave the second line in place while the asynchronous preview loads.
    /// Move dates to their own line rather than wrapping the filename on
    /// narrower screens or at larger Dynamic Type sizes.
    private func fileLabel(_ file: MemoryFileItem) -> some View {
        let date = file.modifiedDate ?? (file.missing ? R20UIStrings.text("未创建", "Not created") : R20UIStrings.text("时间未知", "Unknown date"))
        return VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: file.name).font(.body).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: date).font(.caption2).foregroundColor(.secondary).fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: file.name).font(.body).lineLimit(2).truncationMode(.middle)
                    Text(verbatim: date).font(.caption2).foregroundColor(.secondary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if file.missing {
                    Text(R20UIStrings.text("点按编辑，保存后创建", "Edit and save to create"))
                } else {
                    Text(verbatim: file.fileSize).layoutPriority(1)
                }
                if !file.preview.isEmpty {
                    Text(verbatim: file.preview).lineLimit(1)
                }
            }
            .font(.caption).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Force sync needs iOS 17 (`forceSyncMemory`); on iOS 16 the menu stays hidden.
    private var showsForceSync: Bool {
        guard #available(iOS 17.0, *) else { return false }
        return iCloudSyncEnabled
    }

    @available(iOS 17.0, *)
    private func forceSyncMemory() async {
        let count = await ForceSyncHelper.markMemoryDirty()
        await ForceSyncHelper.bidirectionalSync(
            recordTypes: ["MemoryGlobalV2", "MemoryDailyV2"])
        forceSyncToast = AppLocalized("Synced \(count) memory files")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            forceSyncToast = nil
        }
    }

    nonisolated private static func scanFiles() -> [MemoryFileItem] {
        let fm = FileManager.default
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        try? fm.createDirectory(at: memDir, withIntermediateDirectories: true)

        // GLOBAL.md is a virtual editor row until saved. Do not create an empty
        // file here: the sync scanner may treat its mtime as an actual edit.
        let globalURL = memDir.appendingPathComponent("GLOBAL.md")
        var items: [MemoryFileItem] = []

        let keys = MemoryFileItem.resourceKeys
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        func row(_ url: URL, global: Bool) -> MemoryFileItem? {
            let fresh = URL(fileURLWithPath: url.path)
            let info = try? fresh.resourceValues(forKeys: keys)
            guard global || info?.isRegularFile == true else { return nil }
            let attributes = info?.contentModificationDate == nil || info?.fileSize == nil
                ? try? fm.attributesOfItem(atPath: fresh.path) : nil
            let modified = info?.contentModificationDate ?? (attributes?[.modificationDate] as? Date)
            let bytes = info?.fileSize ?? (attributes?[.size] as? NSNumber)?.intValue
            return MemoryFileItem(name: url.lastPathComponent, isGlobal: global,
                                  revision: info.flatMap(MemoryFileItem.Revision.init),
                                  missing: global && attributes == nil && info == nil && !fm.fileExists(atPath: fresh.path),
                                  modifiedDate: modified.map { formatter.string(from: $0) },
                                  fileSize: bytes.map { formatFileSize($0) } ?? "—", preview: "")
        }
        if let global = row(globalURL, global: true) { items.append(global) }

        // Daily logs sorted by name descending
        if let files = try? fm.contentsOfDirectory(at: memDir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) {
            let dailyFiles = files
                .filter { $0.pathExtension == "md" && $0.lastPathComponent.caseInsensitiveCompare("GLOBAL.md") != .orderedSame }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }

            for url in dailyFiles {
                guard !Task.isCancelled else { return [] }
                if let item = row(url, global: false) { items.append(item) }
            }
        }

        return items
    }

    private func deleteFile(_ file: MemoryFileItem) {
        let name = file.name
        let staleMessage = R20UIStrings.text("文件已变化，请重新确认。", "File changed. Please confirm again.")
        guard file.canDelete, let revision = file.revision,
              memoryFiles.contains(where: { $0.name == name && $0.canDelete && $0.revision == revision }) else {
            deletionError = staleMessage
            return
        }
        guard deleting.insert(name).inserted else { return }
        Task {
            defer { deleting.remove(name) }
            do {
                let removed = try await Task.detached(priority: .utility) {
                    let url = AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent(name)
                    let info = try url.resourceValues(forKeys: MemoryFileItem.resourceKeys)
                    guard MemoryFileItem.Revision(info) == revision else { return false }
                    try FileManager.default.removeItem(at: url)
                    return true
                }.value
                guard removed else {
                    deletionError = staleMessage
                    refresh &+= 1
                    return
                }
                let stem = (name as NSString).deletingPathExtension
                _ = await ChatStore.shared.markDirty(recordType: "MemoryDailyV2", recordId: stem, operation: "delete")
                memoryFiles.removeAll { $0.name == name && $0.revision == revision }
                refresh &+= 1
                NotificationCenter.default.post(name: .memoryFilesDidChange, object: nil)
            } catch {
                deletionError = "\(name): \(error.localizedDescription)"
                refresh &+= 1
            }
        }
    }

    nonisolated private static func preview(name: String) -> String {
        let url = AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent(name)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8192) else { return "" }
        let sample = String(decoding: data, as: UTF8.self)
        let first = sample.split(separator: "\n", omittingEmptySubsequences: true).first {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.isEmpty && !line.hasPrefix("<!--")
        }
        return String((first ?? "").prefix(100))
    }

    nonisolated private static func formatFileSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }

}

// MARK: - Data Model

private struct MemoryFileItem: Identifiable, Equatable, Sendable {
    static let resourceKeys: Set<URLResourceKey> = [
        .creationDateKey, .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey
    ]

    // Previews may arrive during confirmation; compare disk metadata, not preview text.
    struct Revision: Equatable, Sendable {
        let created: Date
        let modified: Date
        let size: Int

        init?(_ info: URLResourceValues) {
            guard info.isRegularFile == true, info.isSymbolicLink == false,
                  let created = info.creationDate, let modified = info.contentModificationDate,
                  let size = info.fileSize else { return nil }
            self.created = created
            self.modified = modified
            self.size = size
        }
    }

    let name: String
    let isGlobal: Bool
    let revision: Revision?
    var canDelete: Bool {
        !isGlobal && revision != nil && name.caseInsensitiveCompare("GLOBAL.md") != .orderedSame
    }
    let missing: Bool
    let modifiedDate: String?
    let fileSize: String
    var preview: String
    var id: String { name }
}

// MARK: - Memory File Edit View

private struct MemoryFileEditView: View {
    let fileName: String
    let isGlobal: Bool
    @State private var content: String = ""
    @State private var hasChanges = false
    @State private var saveError: String?
    /// One-shot suppression flag so `content = …` driven by external
    /// refreshes (onAppear / inbound sync) doesn't trip the
    /// `onChange { hasChanges = true }` and leave the Save button stuck.
    @State private var suppressNextChange = false

    private var fileURL: URL {
        AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent(fileName)
    }

    var body: some View {
        VStack(spacing: 0) {
            if isGlobal {
                Text(AppLocalized("Persistent instructions and preferences visible to the agent in every session. You can edit it here, or just ask the agent to help organize and update this memory."))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }

            if let saveError {
                Text(saveError)
                    .foregroundColor(.red)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
            }

            TextEditor(text: $content)
                .font(.system(.caption, design: .monospaced))
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: content) { _ in
                    if suppressNextChange {
                        suppressNextChange = false
                    } else {
                        hasChanges = true
                    }
                }
        }
        // Daily-log path renders only the TextEditor inside the VStack —
        // without an explicit container max-height the TextEditor's
        // intrinsic content size collapses to 0 on iOS 26 and the file
        // body never appears (user screenshot 2026-05-23 17:02 — fully
        // blank pane under "2026-05-21.md" nav title). Anchor the VStack
        // to the available space so the TextEditor has somewhere to live.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(fileName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // [T-global-memory-save-always-visible] Save is ALWAYS visible
            // once the editor is open. Previously it was gated on `hasChanges`,
            // which only flips via `onChange(of: content)`. On macOS a paste
            // (and some drag/IME inserts) doesn't reliably fire that onChange
            // until the next keystroke, so the button stayed hidden and the
            // user had to press Return to reveal it. Keeping it always present
            // sidesteps every input-source quirk. `save()` is a harmless
            // no-op rewrite when nothing changed.
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Save")) { save() }
            }
        }
        .onAppear {
            let raw = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
            suppressNextChange = content != raw
            content = raw
            hasChanges = false
        }
        // Inbound sync / tool writes may update this file while the user is
        // viewing it. Re-read from disk so the editor doesn't stay stuck on
        // a stale snapshot. If the user has unsaved local edits we skip the
        // refresh to avoid clobbering their typing — they keep editing the
        // pre-merge text and can decide later whether to overwrite. The
        // post on .save() will fire this listener too, but hasChanges is
        // already false at that point so re-reading is a harmless no-op.
        .onReceive(NotificationCenter.default.publisher(for: .memoryFilesDidChange)) { _ in
            guard !hasChanges else { return }
            let fresh = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
            if fresh != content {
                suppressNextChange = true
                content = fresh
            }
        }
    }

    private func save() {
        let fm = FileManager.default
        try? fm.createDirectory(at: AIChatViewModel.minisMemoryPersistentDir, withIntermediateDirectories: true)
        do {
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            hasChanges = false
            saveError = nil
            // [T-toast-feedback] Confirm the save succeeded — the screen
            // doesn't dismiss or change, so without this the user gets no
            // signal that the write landed.
            MinisToast.show(AppLocalized("Saved"))
            // Enqueue for iCloud v2 sync. GLOBAL.md uses its own singleton
            // record; per-day logs use the dateKey from the filename.
            if isGlobal {
                Task {
                    await ChatStore.shared.markDirty(recordType: "MemoryGlobalV2",
                                                     recordId: "memory-global")
                }
            } else {
                let stem = (fileName as NSString).deletingPathExtension
                Task {
                    await ChatStore.shared.markDirty(recordType: "MemoryDailyV2",
                                                     recordId: stem)
                }
            }
            NotificationCenter.default.post(name: .memoryFilesDidChange, object: nil)
        } catch {
            saveError = error.localizedDescription
        }
    }
}

extension Notification.Name {
    /// Posted after a memory file (GLOBAL.md or daily log) is written
    /// locally — either by the user editing in MemoryManagementView, by
    /// memory_write tool, or by an inbound iCloud sync merge. Observers
    /// can use this to refresh their in-memory snapshot of memory files.
    static let memoryFilesDidChange = Notification.Name("com.openminis.app.memoryFilesDidChange")
}
