//
//  FileGuardSettingsView.swift
//  MinisApp
//
//  [FEAT-minis-fileguard] Settings › Storage › File Deletion Protection.
//
//  The page lists the folders a shell command's deletes are confirmed in, and
//  one switch per folder. The five built-in categories mirror the Minis Bot
//  keys `files.protect.{shared,memory,skills,mcpServers,workspace}`, with the
//  documented defaults (shared / memory / skills / MCP servers ON, workspace
//  OFF). Every writable external folder has its own switch, default ON.
//
//  The switches write to the App Group defaults and immediately rebuild the
//  guard's table (FileDeletionGuard.reloadConfiguration), so turning a folder
//  off lets the very next delete through without a dialog — no relaunch.
//

import SwiftUI

struct FileGuardSettingsView: View {
    @StateObject private var model = FileGuardSettingsModel()

    var body: some View {
        List {
            Section {
                Text(AppLocalized("Minis asks you before a command deletes a file in a protected folder, replaces one by renaming another over it, or overwrites or truncates an existing file (for example “> file”, cp, dd or truncate). Read-only access and creating new files are never asked about."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(header: Text(AppLocalized("Protected Folders"))) {
                ForEach(model.categories) { row in
                    FileGuardSwitchRow(
                        title: row.title,
                        subtitle: row.guestPath,
                        systemImage: row.symbol,
                        isOn: Binding(
                            get: { row.isOn },
                            set: { model.setCategory(row, on: $0) }
                        )
                    )
                }
            }

            if !model.mounts.isEmpty {
                Section(header: Text(AppLocalized("External Folders"))) {
                    ForEach(model.mounts) { mount in
                        FileGuardSwitchRow(
                            title: mount.name,
                            subtitle: mount.guestPath,
                            systemImage: "externaldrive",
                            isOn: Binding(
                                get: { mount.isOn },
                                set: { model.setMount(mount, on: $0) }
                            )
                        )
                    }
                }
            } else {
                Section(header: Text(AppLocalized("External Folders"))) {
                    Text(AppLocalized("None"))
                        .foregroundColor(.secondary)
                }
            }

            Section {
                Text(AppLocalized("A refusal fails the command with “Operation not permitted” and tells the assistant it was your decision, so it does not retry a different way. Confirmed changes are first copied to Recovery Trash; if that copy cannot be saved, nothing is changed."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(header: Text(AppLocalized("Recovery Trash"))) {
                Toggle(isOn: Binding(
                    get: { model.trashEnabled },
                    set: { model.setTrashEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppLocalized("Keep a recovery copy"))
                        Text(AppLocalized("Copy a file to the trash before a confirmed delete, replacement or overwrite in a protected folder."))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(.accentColor)

                NavigationLink {
                    FileGuardTrashListView()
                } label: {
                    HStack {
                        Text(AppLocalized("Saved Copies"))
                        Spacer()
                        Text(AppLocalized("\(model.trashCount) item(s) · \(model.trashSizeText)"))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                .accessibilityIdentifier("fileGuard.trash.open")
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("File Deletion Protection"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reload() }
    }
}

// MARK: - Row

private struct FileGuardSwitchRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 10) {
                Image(systemName: CompatSymbol.resolve(systemImage))
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(subtitle)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .tint(.accentColor)
        .accessibilityIdentifier("fileGuard.switch.\(subtitle)")
    }
}

// MARK: - Model

struct FileGuardCategoryRow: Identifiable {
    let id: String          // the UserDefaults key
    let title: String
    let guestPath: String
    let symbol: String
    var isOn: Bool
    let defaultOn: Bool
}

struct FileGuardMountRow: Identifiable {
    let id: String
    let name: String
    let guestPath: String
    var isOn: Bool
}

@MainActor
final class FileGuardSettingsModel: ObservableObject {
    @Published var categories: [FileGuardCategoryRow] = []
    @Published var mounts: [FileGuardMountRow] = []
    @Published var trashEnabled: Bool = true
    @Published var trashCount: Int = 0
    @Published var trashBytes: Int64 = 0

    private var defaults: UserDefaults {
        SharedContainerStore.sharedDefaults ?? .standard
    }

    func reload() {
        categories = [
            FileGuardCategoryRow(id: FileGuardSettings.sharedKey,
                                 title: AppLocalized("Shared"),
                                 guestPath: AIChatViewModel.minisSharedLinuxDir,
                                 symbol: "folder.fill",
                                 isOn: read(FileGuardSettings.sharedKey, true),
                                 defaultOn: true),
            FileGuardCategoryRow(id: FileGuardSettings.memoryKey,
                                 title: AppLocalized("Memory & Soul"),
                                 guestPath: AIChatViewModel.minisMemoryLinuxDir,
                                 symbol: "brain",
                                 isOn: read(FileGuardSettings.memoryKey, true),
                                 defaultOn: true),
            FileGuardCategoryRow(id: FileGuardSettings.skillsKey,
                                 title: AppLocalized("Skills"),
                                 guestPath: AIChatViewModel.minisSkillsLinuxDir,
                                 symbol: "sparkles",
                                 isOn: read(FileGuardSettings.skillsKey, true),
                                 defaultOn: true),
            FileGuardCategoryRow(id: FileGuardSettings.mcpServersKey,
                                 title: AppLocalized("MCP Servers"),
                                 guestPath: AIChatViewModel.minisMcpServersLinuxDir,
                                 symbol: "server.rack",
                                 isOn: read(FileGuardSettings.mcpServersKey, true),
                                 defaultOn: true),
            FileGuardCategoryRow(id: FileGuardSettings.workspaceKey,
                                 title: AppLocalized("Workspace"),
                                 guestPath: AIChatViewModel.minisWorkspaceLinuxDir,
                                 symbol: "square.stack.3d.up",
                                 isOn: read(FileGuardSettings.workspaceKey, false),
                                 defaultOn: false),
        ]
        mounts = FileGuardMount.current().map { m in
            FileGuardMountRow(id: m.id, name: m.name, guestPath: m.guestPath,
                              isOn: read(FileGuardSettings.mountKey(m.id), true))
        }
        trashEnabled = read(FileGuardSettings.trashEnabledKey, true)
        refreshTrash()
    }

    var trashSizeText: String {
        ByteCountFormatter.string(fromByteCount: trashBytes, countStyle: .file)
    }

    private func refreshTrash() {
        let stats = FileGuardTrashStore.shared.statistics()
        trashCount = stats.count
        trashBytes = stats.bytes
    }

    func setTrashEnabled(_ on: Bool) {
        write(FileGuardSettings.trashEnabledKey, on)
        trashEnabled = on
    }

    func setCategory(_ row: FileGuardCategoryRow, on: Bool) {
        write(row.id, on)
        if let i = categories.firstIndex(where: { $0.id == row.id }) {
            categories[i].isOn = on
        }
        applyToGuard()
    }

    func setMount(_ row: FileGuardMountRow, on: Bool) {
        write(FileGuardSettings.mountKey(row.id), on)
        if let i = mounts.firstIndex(where: { $0.id == row.id }) {
            mounts[i].isOn = on
        }
        applyToGuard()
    }

    private func read(_ key: String, _ fallback: Bool) -> Bool {
        if defaults.object(forKey: key) == nil { return fallback }
        return defaults.bool(forKey: key)
    }

    private func write(_ key: String, _ value: Bool) {
        defaults.set(value, forKey: key)
        defaults.synchronize()
    }

    private func applyToGuard() {
        // Rebuild the table and update the hook's fast path immediately; the
        // change also survives relaunch through the defaults above.
        FileDeletionGuard.shared.reloadConfiguration()
        NotificationCenter.default.post(name: .fileGuardTableChanged, object: nil)
    }
}

// MARK: - [R19.5] Recovery Trash: list, per-item restore, empty, limits

struct FileGuardTrashListView: View {
    @StateObject private var model = FileGuardTrashModel()
    @State private var pendingRestore: FileGuardTrashItem?
    @State private var showEmptyConfirm = false

    var body: some View {
        List {
            if model.corrupt {
                Section {
                    Text(AppLocalized("The Recovery Trash index could not be read (it may be damaged or from another app version). Empty the trash to reset it; nothing is deleted from your folders."))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section(header: Text(AppLocalized("Automatic Cleanup"))) {
                Picker(AppLocalized("Size Limit"), selection: Binding(
                    get: { model.maxBytesChoice },
                    set: { model.setMaxBytes($0) }
                )) {
                    ForEach(model.byteChoices, id: \.self) { value in
                        Text(FileGuardTrashModel.byteLabel(value)).tag(value)
                    }
                }
                Picker(AppLocalized("Item Limit"), selection: Binding(
                    get: { model.maxItemsChoice },
                    set: { model.setMaxItems($0) }
                )) {
                    ForEach(model.itemChoices, id: \.self) { value in
                        Text("\(value)").tag(value)
                    }
                }
                Text(AppLocalized("When either limit is exceeded, the oldest saved copies are removed first. The copy saved for the change you just confirmed is always kept."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(header: Text(AppLocalized("Saved Copies"))) {
                if model.items.isEmpty {
                    Text(AppLocalized("No saved copies."))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(model.items, id: \.id) { item in
                        FileGuardTrashRow(item: item, subtitle: model.subtitle(for: item)) {
                            pendingRestore = item
                        }
                    }
                }
            }

            if let message = model.message {
                Section {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Button(role: .destructive) {
                    showEmptyConfirm = true
                } label: {
                    Text(AppLocalized("Empty Recovery Trash"))
                }
                .disabled(model.items.isEmpty && model.corrupt == false)
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(AppLocalized("Recovery Trash"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.reload() }
        .alert(AppLocalized("Restore this item?"), isPresented: Binding(
            get: { pendingRestore != nil },
            set: { if !$0 { pendingRestore = nil } }
        )) {
            Button(AppLocalized("Cancel"), role: .cancel) { pendingRestore = nil }
            Button(AppLocalized("Restore")) {
                if let item = pendingRestore { model.restore(item) }
                pendingRestore = nil
            }
        } message: {
            Text(pendingRestore.map {
                AppLocalized("Put \($0.guestPath) back where it came from? Existing files are never overwritten.")
            } ?? "")
        }
        .confirmationDialog(AppLocalized("Empty the Recovery Trash?"), isPresented: $showEmptyConfirm, titleVisibility: .visible) {
            Button(AppLocalized("Empty Trash"), role: .destructive) { model.emptyAll() }
            Button(AppLocalized("Cancel"), role: .cancel) {}
        } message: {
            Text(AppLocalized("This permanently removes every saved copy. It does not touch your folders."))
        }
    }
}

private struct FileGuardTrashRow: View {
    let item: FileGuardTrashItem
    let subtitle: String
    let onRestore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.guestPath)
                .font(.system(.subheadline, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
            Text(subtitle)
                .font(.footnote)
                .foregroundColor(.secondary)
            if item.hostPath != item.guestPath {
                Text(item.hostPath)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button(action: onRestore) {
                Text(AppLocalized("Restore"))
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("fileGuard.trash.item.\(item.id)")
    }
}

@MainActor
final class FileGuardTrashModel: ObservableObject {
    @Published var items: [FileGuardTrashItem] = []
    @Published var corrupt: Bool = false
    @Published var message: String?
    @Published var maxBytesChoice: Int64 = FileGuardTrashLimits.standard.maxBytes
    @Published var maxItemsChoice: Int = FileGuardTrashLimits.standard.maxItems

    private static let byteOptions: [Int64] = [
        256 * 1024 * 1024, 512 * 1024 * 1024,
        1024 * 1024 * 1024, 2048 * 1024 * 1024,
    ]
    private static let itemOptions: [Int] = [50, 100, 200, 500]

    private var defaults: UserDefaults {
        SharedContainerStore.sharedDefaults ?? .standard
    }

    var byteChoices: [Int64] {
        return Self.byteOptions.contains(maxBytesChoice)
            ? Self.byteOptions : (Self.byteOptions + [maxBytesChoice]).sorted()
    }

    var itemChoices: [Int] {
        return Self.itemOptions.contains(maxItemsChoice)
            ? Self.itemOptions : (Self.itemOptions + [maxItemsChoice]).sorted()
    }

    static func byteLabel(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    func reload() {
        let store = FileGuardTrashStore.shared
        items = store.list()
        corrupt = store.manifestIsReadable() == false
        let storedBytes = defaults.object(forKey: FileGuardSettings.trashMaxBytesKey) == nil
            ? Int(FileGuardSettings.defaultTrashMaxBytes)
            : defaults.integer(forKey: FileGuardSettings.trashMaxBytesKey)
        let storedItems = defaults.object(forKey: FileGuardSettings.trashMaxItemsKey) == nil
            ? FileGuardSettings.defaultTrashMaxItems
            : defaults.integer(forKey: FileGuardSettings.trashMaxItemsKey)
        let limits = FileGuardSettings.trashLimits(maxBytes: Int64(storedBytes), maxItems: storedItems)
        maxBytesChoice = limits.maxBytes
        maxItemsChoice = limits.maxItems
    }

    func subtitle(for item: FileGuardTrashItem) -> String {
        let kind: String
        if item.kind == FileGuardTrashKind.directory.rawValue {
            kind = AppLocalized("Empty folder")
        } else if item.followedSymlink {
            kind = AppLocalized("Previous contents (file)")
        } else if item.kind == FileGuardTrashKind.symlink.rawValue {
            kind = AppLocalized("Symbolic link")
        } else {
            kind = AppLocalized("File")
        }
        let action: String
        if let operation = FileGuardOperation(rawValue: item.operation) {
            switch operation {
            case .unlink, .rmdir: action = AppLocalized("Delete")
            case .replace: action = AppLocalized("Replace")
            case .overwrite: action = AppLocalized("Overwrite")
            case .truncate: action = AppLocalized("Truncate")
            }
        } else {
            action = AppLocalized("Change")
        }
        let when = DateFormatter.localizedString(
            from: Date(timeIntervalSince1970: item.deletedAt), dateStyle: .medium, timeStyle: .short)
        if item.kind == FileGuardTrashKind.file.rawValue {
            let size = ByteCountFormatter.string(fromByteCount: item.size ?? 0, countStyle: .file)
            return "\(action) · \(kind) · \(size) · \(when)"
        }
        return "\(action) · \(kind) · \(when)"
    }

    func setMaxBytes(_ value: Int64) {
        defaults.set(Int(value), forKey: FileGuardSettings.trashMaxBytesKey)
        defaults.synchronize()
        maxBytesChoice = value
        applyLimits()
    }

    func setMaxItems(_ value: Int) {
        defaults.set(value, forKey: FileGuardSettings.trashMaxItemsKey)
        defaults.synchronize()
        maxItemsChoice = value
        applyLimits()
    }

    private func applyLimits() {
        let limits = FileGuardSettings.trashLimits(maxBytes: maxBytesChoice, maxItems: maxItemsChoice)
        let evicted = FileGuardTrashStore.shared.enforceLimits(limits)
        if evicted > 0 {
            message = String(format: AppLocalized("Removed the %d oldest saved copies to fit the new limit."), evicted)
        }
        items = FileGuardTrashStore.shared.list()
    }

    func restore(_ item: FileGuardTrashItem) {
        do {
            _ = try FileDeletionGuard.shared.restoreTrashItem(id: item.id)
            message = AppLocalized("Restored \(item.guestPath).")
        } catch let error as FileGuardTrashError {
            switch error {
            case .destinationExists:
                message = AppLocalized("Nothing was restored: \(item.guestPath) already exists. Remove or rename it first.")
            case .destinationOutsideProtectedFolder:
                message = AppLocalized("Nothing was restored: the original folder is no longer protected, or the item's path could not be verified.")
            case .notFound:
                message = AppLocalized("That saved copy is no longer in the Recovery Trash.")
            case .missingPayload:
                message = AppLocalized("Nothing was restored: the saved bytes are missing.")
            case .invalidPath, .unsupportedType, .ioFailure:
                message = AppLocalized("Could not restore \(item.guestPath).")
            }
        } catch {
            message = AppLocalized("Could not restore \(item.guestPath).")
        }
        items = FileGuardTrashStore.shared.list()
    }

    func emptyAll() {
        do {
            let removed = try FileGuardTrashStore.shared.empty()
            message = String(format: AppLocalized("Removed %d saved copies permanently."), removed)
        } catch {
            message = AppLocalized("Could not empty the Recovery Trash.")
        }
        items = FileGuardTrashStore.shared.list()
        corrupt = FileGuardTrashStore.shared.manifestIsReadable() == false
    }
}

extension Notification.Name {
    /// Posted whenever a protection switch changes (Minis Bot's
    /// `FileGuardTableChanged`).
    static let fileGuardTableChanged = Notification.Name("FileGuardTableChanged")
}
