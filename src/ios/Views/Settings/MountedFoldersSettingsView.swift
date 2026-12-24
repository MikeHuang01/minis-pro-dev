//
//  MountedFoldersSettingsView.swift
//  MinisApp
//
//  Settings screen for managing user-mounted external folders. Lets the user
//  pick a folder from iOS Files (e.g. an Obsidian vault in iCloud Drive),
//  give it a custom name, and mount it at /var/minis/mounts/<name>.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let mountUILogger = AppLogger(category: "MountedFoldersUI")

/// Wrapper so we can drive the Add-Mount sheet via `.sheet(item:)`, which
/// guarantees the URL is present when the sheet is constructed. Using two
/// stacked `.sheet(isPresented:)` modifiers races on first pick: the
/// AddMountSheet is built before `pendingPickedURL` has propagated, so its
/// "Source path" section renders empty until the next attempt.
private struct PendingMount: Identifiable {
    let id = UUID()
    let url: URL
    var name: String
    var allowWrite: Bool
}

struct MountedFoldersSettingsView: View {
    @StateObject private var model = MountedFoldersViewModel()
    @State private var showingPicker = false
    @State private var pendingMount: PendingMount?
    @State private var errorText: String?
    // [T-system-folder-mount] Jailbreak / TrollStore only.
    @State private var showSystemMount = false
    @ObservedObject private var deviceEnvironment = DeviceEnvironmentObserver.shared

    var body: some View {
        List {
            Section {
                InfoBanner()
            }

            if model.entries.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: CompatSymbol.resolve("externaldrive.badge.plus"))
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text(AppLocalized("No mounted folders"))
                            .font(.headline)
                        Text(AppLocalized("Tap + to pick a folder from Files (e.g. an Obsidian vault in iCloud Drive)."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                Section {
                    ForEach(model.entries) { entry in
                        NavigationLink {
                            MountDetailView(
                                context: detailContext(for: entry),
                                onDismiss: { model.refresh() }
                            )
                        } label: {
                            MountedFolderRow(
                                entry: entry,
                                state: model.state(for: entry.id),
                                sourceURL: model.resolvedURL(for: entry.id)
                            )
                        }
                        .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {

                            CompatSwipeAction(AppLocalized("Remove"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                                model.remove(id: entry.id)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(AppLocalized("Mounted Folders"))
                        Spacer()
                        Text("\(model.entries.count) / \(MountedFoldersManager.maxMountCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(model.isAtCapacity ? .orange : .secondary)
                    }
                } footer: {
                    if model.isAtCapacity {
                        Text(AppLocalized("Mount limit reached. Remove an existing mount before adding a new one."))
                            .foregroundColor(.orange)
                    }
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Mount External Folders"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                // [T-system-folder-mount] On a jailbreak / TrollStore device the
                // "+" becomes a menu that also offers a direct system-path
                // mount; on a stock device it stays the plain Files picker.
                if deviceEnvironment.info.supportsDeviceShell {
                    Menu {
                        Button {
                            showingPicker = true
                        } label: {
                            Label(LKey("From Files…"), systemImage: CompatSymbol.resolve("folder"))
                        }
                        Button {
                            showSystemMount = true
                        } label: {
                            Label(LKey("System Folder…"), systemImage: CompatSymbol.resolve("internaldrive"))
                        }
                    } label: {
                        Image(systemName: CompatSymbol.resolve("plus"))
                    }
                    .disabled(model.isAtCapacity)
                } else {
                    Button {
                        showingPicker = true
                    } label: {
                        Image(systemName: CompatSymbol.resolve("plus"))
                    }
                    .disabled(model.isAtCapacity)
                }
            }
        }
        .sheet(isPresented: $showSystemMount) {
            SystemMountSheet { path, name, allowWrite in
                // [T-system-mount-confirm] The error is shown inside the sheet:
                // an alert on the parent cannot present while the sheet is up,
                // so failures used to vanish and the sheet looked dead.
                do {
                    _ = try model.addSystemFolder(path: path, customName: name, userAllowWrite: allowWrite)
                    showSystemMount = false
                    return nil
                } catch {
                    return error.localizedDescription
                }
            } onCancel: {
                showSystemMount = false
            }
        }
        .sheet(isPresented: $showingPicker) {
            FolderPicker { url in
                // `UIDocumentPickerViewController` fires its `didPickDocumentsAt`
                // delegate *after* SwiftUI has already started dismissing the
                // sheet, but we still need to wait until the dismissal fully
                // finishes before presenting a second sheet — iOS refuses to
                // stack two sheets, so assigning `pendingMount` synchronously
                // here silently drops the presentation on first try.
                // Hopping to the next run loop tick lets the picker sheet
                // finish leaving the hierarchy first.
                mountUILogger.info("FolderPicker onPick url=\(url.path)")
                DispatchQueue.main.async {
                    let pm = PendingMount(
                        url: url,
                        name: Self.defaultMountName(for: url),
                        allowWrite: true
                    )
                    mountUILogger.info("async assign pendingMount id=\(pm.id.uuidString) url=\(url.path)")
                    pendingMount = pm
                }
            }
        }
        .sheet(item: $pendingMount) { pending in
            // IMPORTANT: read from the `pending` closure parameter, not from
            // `pendingMount?.url` — the Optional state binding can be
            // momentarily nil while SwiftUI re-routes the sheet, which blanks
            // out the Source Path field.
            AddMountSheet(
                sourceURL: pending.url,
                name: Binding(
                    get: { pendingMount?.name ?? pending.name },
                    set: { pendingMount?.name = $0 }
                ),
                allowWrite: Binding(
                    get: { pendingMount?.allowWrite ?? pending.allowWrite },
                    set: { pendingMount?.allowWrite = $0 }
                ),
                onCancel: {
                    pendingMount = nil
                },
                onConfirm: {
                    let current = pendingMount ?? pending
                    do {
                        _ = try model.add(
                            pickedURL: current.url,
                            customName: current.name,
                            userAllowWrite: current.allowWrite
                        )
                    } catch {
                        errorText = error.localizedDescription
                    }
                    pendingMount = nil
                }
            )
        }
        .compatAlert(AppLocalized("Error"),
               isPresented: Binding(get: { errorText != nil },
                                    set: { if !$0 { errorText = nil } }),
            message: errorText ?? "") {

            CompatAlertAction(AppLocalized("OK"), role: .cancel) {
                errorText = nil 
            }
        }
    }

    /// Build the MountDetailView context for an external-mount entry.
    private func detailContext(for entry: MountedFolderEntry) -> MountDetailContext {
        // Host URL for Browse Files goes through the fakefs symlink so the
        // breadcrumb shows /var/minis/mounts/<name>.
        let mountPath = RootfsManager.shared.dataPath
            .appendingPathComponent("var/minis/mounts", isDirectory: true)
            .appendingPathComponent(entry.name)
        return MountDetailContext(
            kind: .external,
            linuxPath: "/var/minis/mounts/\(entry.name)",
            sourceDisplayName: entry.sourceDisplayName,
            hostURL: mountPath,
            iconName: "externaldrive.fill",
            iconColor: .orange,
            subtitle: nil,
            initialName: entry.name,
            canRename: true,
            externalMountId: entry.id,
            isOSWritable: entry.isWritable,
            initialUserAllowWrite: entry.userAllowWrite,
            sharedFolderName: nil,
            initialVisibleInFiles: true,
            isReadOnlyFromFiles: false
        )
    }

    /// Trivial / meaningless segments often appearing at the end of an iCloud
    /// container identifier's reverse-DNS bundle ID (e.g. `iCloud~com~nssurge~inc`
    /// where "inc" is just the company suffix). We skip these when picking a
    /// friendly default mount name.
    private static let trivialSuffixes: Set<String> = [
        "inc", "ltd", "llc", "app", "co", "corp", "gmbh"
    ]

    /// Default mount name suggestion.
    ///
    /// When the user picks an iCloud Drive app folder, `url.lastPathComponent`
    /// is often literally "Documents" because Apple's ubiquity container
    /// structure is:
    ///     .../Mobile Documents/iCloud~<team>~<bundle-parts>/Documents/
    ///
    /// Using "Documents" as the mount name gives no hint about which app the
    /// folder belongs to. We detect that case and instead derive the name
    /// from the parent container, picking the most meaningful segment of the
    /// reverse-DNS bundle ID (e.g. `iCloud~com~nssurge~inc` → `nssurge`, not
    /// `inc`).
    private static func defaultMountName(for url: URL) -> String {
        let lastName = url.lastPathComponent
        let candidate: String
        if lastName == "Documents" {
            // Walk up: parent is the ubiquity container directory.
            let parent = url.deletingLastPathComponent()
            let parentName = parent.lastPathComponent
            if parentName.hasPrefix("iCloud~") {
                // Format: "iCloud~<team>~<bundle-component-1>~<bundle-component-2>..."
                // Drop the "iCloud" prefix and the TLD-like team segment
                // (index 1, usually "com" / "net" / "org" / "io" / "md").
                let parts = parentName.split(separator: "~").map(String.init)
                let remaining = Array(parts.dropFirst(2)) // drop "iCloud" + team
                // Prefer the last segment that isn't a trivial corporate suffix.
                let best = remaining.reversed().first { segment in
                    !Self.trivialSuffixes.contains(segment.lowercased())
                } ?? remaining.last ?? parts.last ?? lastName
                candidate = best
            } else if !parentName.isEmpty {
                // Not an iCloud container but still called Documents —
                // fall back to the parent name for disambiguation.
                candidate = parentName
            } else {
                candidate = lastName
            }
        } else {
            candidate = lastName
        }

        let cleaned = candidate
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
        return cleaned.isEmpty ? "mount" : cleaned
    }
}

// MARK: - Banner

private struct InfoBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(LKey("Mount external folders"), systemImage: CompatSymbol.resolve("info.circle"))
                .font(.subheadline.weight(.semibold))
            Text(AppLocalized("Picked folders are bind-mounted at /var/minis/mounts/<name>. You can browse them in Browse Files and read/write them directly from the iSH shell, just like /var/minis/shared. Up to 10 folders can be mounted at a time."))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Row

private struct MountedFolderRow: View {
    let entry: MountedFolderEntry
    let state: MountActivationState
    let sourceURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: CompatSymbol.resolve("folder.fill"))
                    .foregroundColor(.blue)
                Text(entry.name)
                    .font(.body.weight(.medium))
                accessBadge
                Spacer()
            }
            Text("/var/minis/mounts/\(entry.name)")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: "← \(sourceURL?.path ?? entry.sourceDisplayName)")
                .font(.caption2)
                .foregroundColor(Color(UIColor.tertiaryLabel))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }

    /// Small pill reflecting the effective write state of this mount:
    /// - "R/W": the OS allows writes AND the user allowed writes
    /// - "Locked": the OS allows writes but the user set Allow Writes = off
    /// - "Read-only": the OS itself does not allow writes (user choice n/a)
    @ViewBuilder
    private var accessBadge: some View {
        if !entry.isWritable {
            badgePill(text: AppLocalized("Read-only"), color: .orange)
        } else if !entry.userAllowWrite {
            badgePill(text: AppLocalized("Locked"), color: .purple)
        } else {
            badgePill(text: AppLocalized("R/W"), color: .green)
        }
    }

    private func badgePill(text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule().strokeBorder(color.opacity(0.5), lineWidth: 1)
            )
    }
}

// MARK: - Add mount sheet

// MARK: - [T-system-folder-mount] System folder mount sheet

/// Mount a device system path directly, without the Files picker. Only reached
/// on a jailbreak / TrollStore device (the "+" menu hides this entry otherwise).
private struct SystemMountSheet: View {
    /// Returns an error message to show in the sheet, nil on success.
    let onConfirm: (_ path: String, _ name: String, _ allowWrite: Bool) -> String?
    let onCancel: () -> Void

    @State private var errorMessage: String?
    @State private var path: String = ""
    @State private var name: String = ""
    @State private var allowWrite: Bool = false
    @State private var nameEditedByUser = false

    /// Common roots offered as one-tap shortcuts.
    private struct Suggestion: Identifiable {
        let id = UUID()
        let path: String
        let label: String
    }
    private static let suggestions: [Suggestion] = [
        Suggestion(path: "/", label: "/"),
        Suggestion(path: "/var/mobile", label: "/var/mobile"),
        Suggestion(path: "/var/mobile/Documents", label: "Documents"),
        Suggestion(path: "/var/jb", label: "/var/jb"),
        Suggestion(path: "/etc", label: "/etc"),
        Suggestion(path: "/var/log", label: "/var/log"),
        Suggestion(path: "/var/tmp", label: "/var/tmp"),
    ]

    /// Full-width slashes and stray spaces from a CJK keyboard are normalised,
    /// and a trailing slash is dropped ("/var/mobile/" → "/var/mobile").
    private var trimmedPath: String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "／", with: "/")
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// The typed name, or the path's last component when the field is empty
    /// ("/" mounts as "root").
    private var effectiveName: String {
        let typed = name.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { return typed }
        let last = (trimmedPath as NSString).lastPathComponent
        return (last.isEmpty || last == "/") ? "root" : last.replacingOccurrences(of: ".", with: "_")
    }

    private var canConfirm: Bool {
        trimmedPath.hasPrefix("/") && MountedFolderEntry.isValidMountName(effectiveName)
    }

    private func confirm() {
        errorMessage = onConfirm(trimmedPath, effectiveName, allowWrite)
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    TextField(LKey("/var/mobile/Documents"), text: $path)
                        .autocorrectionDisabled(true)
                        .compat14TextInputAutocapitalization(.never)
                        .onChange(of: path) { newValue in
                            // Default the mount name to the last path component
                            // until the user types their own.
                            errorMessage = nil
                            if !nameEditedByUser {
                                name = ""
                            }
                        }
                } header: {
                    Text(LKey("System Path"))
                } footer: {
                    Text(LKey("An absolute path on the device, e.g. /var/mobile or /var/jb. Credential stores and private databases (keychains, SMS, photo library) are blocked."))
                }

                Section {
                    ForEach(Self.suggestions) { s in
                        Button {
                            path = s.path
                        } label: {
                            HStack {
                                Text(s.label)
                                Spacer()
                                Text(s.path).foregroundColor(.secondary)
                                    .font(.system(.caption, design: .monospaced))
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                        .foregroundColor(.primary)
                    }
                } header: {
                    Text(LKey("Common Locations"))
                }

                Section {
                    TextField(effectiveName, text: $name)
                        .autocorrectionDisabled(true)
                        .compat14TextInputAutocapitalization(.never)
                        .onChange(of: name) { newValue in nameEditedByUser = !newValue.isEmpty }
                    Toggle(LKey("Allow writing"), isOn: $allowWrite)
                } header: {
                    Text(LKey("Mount As"))
                } footer: {
                    Text(LKey("Mounted at /var/minis/mounts/<name>. Writing is allowed only where the device write policy permits it; read-only system locations stay read-only regardless of this switch."))
                }

                // [T-system-mount-confirm] An in-form button as well as the
                // toolbar one: below iOS 16 a toolbar item's `.disabled` is not
                // always re-evaluated while typing, so the toolbar Mount stayed
                // grey even with a valid path.
                Section {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    Button(action: confirm) {
                        HStack {
                            Spacer()
                            Text(AppLocalized("Mount")).fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(!canConfirm)
                }
            }
            .navigationTitle(LKey("System Folder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Mount"), action: confirm)
                        .disabled(!canConfirm)
                }
            }
        }
    }
}

private struct AddMountSheet: View {
    let sourceURL: URL?
    @Binding var name: String
    @Binding var allowWrite: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        CompatNavigationStack {
            Form {
                if let url = sourceURL {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(AppLocalized("Source path"))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                            Text(url.path)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.primary)
                                .compatTextSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    } footer: {
                        Text(AppLocalized("The path above is how iOS exposes the folder you picked. Use it to confirm which app this data belongs to."))
                            .font(.caption2)
                    }
                }

                Section(header: Text(LKey("Mount name"))) {
                    TextField(AppLocalized("name"), text: $name)
                        .compat14TextInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text(AppLocalized("This will be the folder name under /var/minis/mounts/"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section {
                    Toggle(isOn: $allowWrite) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppLocalized("Allow writes"))
                            Text(allowWrite
                                ? AppLocalized("AI, shell, and Files browser can modify files in this mount.")
                                : AppLocalized("This mount will be exposed as read-only. Useful for reference vaults you don't want the AI to touch."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text(AppLocalized("Permissions"))
                } footer: {
                    Text(AppLocalized("You can change the write permission later from the mount details page."))
                        .font(.caption)
                }
            }
            .navigationTitle(LKey("New Mount"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Mount"), action: onConfirm)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

// MARK: - Folder picker

private struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}

// MARK: - ViewModel

@MainActor
final class MountedFoldersViewModel: ObservableObject {
    @Published private(set) var entries: [MountedFolderEntry] = []
    @Published private(set) var states: [UUID: MountActivationState] = [:]

    var isAtCapacity: Bool {
        entries.count >= MountedFoldersManager.maxMountCount
    }

    init() {
        refresh()
    }

    func refresh() {
        entries = MountedFoldersManager.shared.entries
        states = MountedFoldersManager.shared.activationStates
    }

    func state(for id: UUID) -> MountActivationState {
        states[id] ?? .failed("")
    }

    /// Resolved host URL for a mount, if currently active. Exposed to row views
    /// so they can display the underlying iOS filesystem path.
    func resolvedURL(for id: UUID) -> URL? {
        MountedFoldersManager.shared.resolvedURL(for: id)
    }

    @discardableResult
    func add(pickedURL: URL, customName: String, userAllowWrite: Bool) throws -> MountedFolderEntry {
        // The document picker gives a URL with scope active; start it once more
        // defensively so MountedFoldersManager's bookmarkData call inside succeeds.
        let started = pickedURL.startAccessingSecurityScopedResource()
        defer { if started { pickedURL.stopAccessingSecurityScopedResource() } }
        let entry = try MountedFoldersManager.shared.add(
            pickedURL: pickedURL,
            customName: customName,
            userAllowWrite: userAllowWrite
        )
        refresh()
        return entry
    }

    /// [T-system-folder-mount] Direct system-path mount (jailbreak / TrollStore).
    @discardableResult
    func addSystemFolder(path: String, customName: String, userAllowWrite: Bool) throws -> MountedFolderEntry {
        let entry = try MountedFoldersManager.shared.addSystemFolder(
            path: path,
            customName: customName,
            userAllowWrite: userAllowWrite
        )
        refresh()
        return entry
    }

    func remove(id: UUID) {
        MountedFoldersManager.shared.remove(id: id)
        refresh()
    }

    func rename(id: UUID, to newName: String) throws {
        try MountedFoldersManager.shared.rename(id: id, to: newName)
        refresh()
    }

    func setUserAllowWrite(id: UUID, to allow: Bool) {
        MountedFoldersManager.shared.setUserAllowWrite(id: id, to: allow)
        refresh()
    }
}
