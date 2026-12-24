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

                Text(AppLocalized("\(model.trashCount) item(s) kept, \(model.trashSizeText)"))
                    .font(.footnote)
                    .foregroundColor(.secondary)

                Button(role: .destructive) {
                    model.emptyTrash()
                } label: {
                    Text(AppLocalized("Empty Recovery Trash"))
                }
                .disabled(model.trashCount == 0)

                if let message = model.trashMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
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
    @Published var trashMessage: String?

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
        trashMessage = nil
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
        trashMessage = nil
    }

    func emptyTrash() {
        do {
            let removed = try FileGuardTrashStore.shared.empty()
            refreshTrash()
            trashMessage = String(format: AppLocalized("Removed %d item(s) permanently."), removed)
        } catch {
            refreshTrash()
            trashMessage = AppLocalized("Could not empty the Recovery Trash.")
        }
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

extension Notification.Name {
    /// Posted whenever a protection switch changes (Minis Bot's
    /// `FileGuardTableChanged`).
    static let fileGuardTableChanged = Notification.Name("FileGuardTableChanged")
}
