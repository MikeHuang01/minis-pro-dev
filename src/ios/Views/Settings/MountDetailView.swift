//
//  MountDetailView.swift
//  MinisApp
//
//  Unified detail page for both "Shared Folders" (shared/skills/memory) and
//  "Mount External Folders" (user-picked external directories). Provides:
//   - Header card with display name, source, linux path, status
//   - Editable name field (external mounts only)
//   - Allow-writes toggle (external mounts, when OS-writable)
//   - Files-visibility toggle (shared folders only)
//   - "Browse Files" button (both)
//   - "Unmount" destructive button (external mounts only)
//   - Top-right Save button enabled only when changes are pending
//

import SwiftUI
import FileProvider

/// Kind of mount this detail page is editing.
enum MountDetailKind {
    case shared
    case external
}

/// Immutable input to the detail view — describes the mount being edited.
struct MountDetailContext: Equatable {
    let kind: MountDetailKind

    // Display
    let linuxPath: String
    let sourceDisplayName: String?
    /// The resolved host URL for the "Browse Files" action.
    let hostURL: URL
    /// SF Symbol name used in the header icon.
    let iconName: String
    /// Icon background color.
    let iconColor: Color
    /// Shown in a subtitle line; optional.
    let subtitle: String?

    // Editable defaults
    let initialName: String
    /// Whether the name can be edited. Shared folders disable this.
    let canRename: Bool

    // External-mount-only state
    let externalMountId: UUID?
    /// OS-level writability. If false, the allow-writes toggle is disabled + off.
    let isOSWritable: Bool
    /// Current user-intent allow-writes flag.
    let initialUserAllowWrite: Bool

    // Shared-folders-only state
    /// For shared folders: the UserDefaults key / subdir name.
    let sharedFolderName: String?
    let initialVisibleInFiles: Bool
    /// Read-only badge for shared folders (skills/memory are read-only from Files).
    let isReadOnlyFromFiles: Bool
}

struct MountDetailView: View {
    let context: MountDetailContext
    let onDismiss: () -> Void

    @Environment(\.presentationMode) private var presentationModeEnvironment

    @State private var nameText: String
    @State private var allowWrite: Bool
    @State private var visibleInFiles: Bool
    @State private var showingBrowser = false
    @State private var showingUnmountConfirm = false
    @State private var errorText: String?

    init(context: MountDetailContext, onDismiss: @escaping () -> Void) {
        self.context = context
        self.onDismiss = onDismiss
        _nameText = State(initialValue: context.initialName)
        _allowWrite = State(initialValue: context.initialUserAllowWrite)
        _visibleInFiles = State(initialValue: context.initialVisibleInFiles)
    }

    // MARK: - Dirty tracking

    private var nameChanged: Bool {
        nameText.trimmingCharacters(in: .whitespaces) != context.initialName
    }

    private var allowWriteChanged: Bool {
        context.kind == .external && allowWrite != context.initialUserAllowWrite
    }

    private var visibilityChanged: Bool {
        context.kind == .shared && visibleInFiles != context.initialVisibleInFiles
    }

    private var hasChanges: Bool {
        nameChanged || allowWriteChanged || visibilityChanged
    }

    private var nameIsValid: Bool {
        MountedFolderEntry.isValidMountName(nameText)
    }

    private var canSave: Bool {
        guard hasChanges else { return false }
        if nameChanged && !nameIsValid { return false }
        return true
    }

    // MARK: - Body

    var body: some View {
        List {
            headerSection

            if context.canRename {
                nameSection
            }

            if context.kind == .external && context.isOSWritable {
                allowWriteSection
            }

            if context.kind == .shared {
                visibilitySection
            }

            browseSection

            if context.kind == .external {
                unmountSection
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(context.canRename ? AppLocalized("Edit Mount") : AppLocalized("Folder Details"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(AppLocalized("Save")) {
                    save()
                }
                .disabled(!canSave)
            }
        }
        .sheet(isPresented: $showingBrowser) {
            CompatNavigationStack {
                FileBrowserView(
                    rootPath: context.hostURL,
                    rootLabel: context.linuxPath
                )
            }
            .settingsNavigationResponse()
        }
        .compatAlert(
            AppLocalized("Unmount this folder?"),
            isPresented: $showingUnmountConfirm,
            message: AppLocalized("The source folder in Files will not be deleted. You can re-mount it later.")) {

            CompatAlertAction(AppLocalized("Unmount"), role: .destructive) {
                unmountExternal()

            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
        }
        .compatAlert(
            AppLocalized("Error"),
            isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            ),
            message: errorText ?? "") {

            CompatAlertAction(AppLocalized("OK"), role: .cancel) {
                errorText = nil 
            }
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: CompatSymbol.resolve(context.iconName))
                    .settingsIconChrome(context.iconColor, font: .system(size: 13), width: 32, height: 32, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 4) {
                    Text(context.initialName)
                        .font(.headline)
                    Text(context.linuxPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let source = context.sourceDisplayName {
                        Text(verbatim: "← \(source)")
                            .font(.caption2)
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                            .lineLimit(1)
                    }
                    if let subtitle = context.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
        }
    }

    private var nameSection: some View {
        Section {
            TextField(AppLocalized("name"), text: $nameText)
                .compat14TextInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if nameChanged && !nameIsValid {
                Text(AppLocalized("Mount name must not be empty, contain '/', or be '.' or '..'."))
                    .font(.caption)
                    .foregroundColor(.red)
            }
        } header: {
            Text(AppLocalized("Name"))
        } footer: {
            Text(AppLocalized("Becomes the folder name under /var/minis/mounts/"))
        }
    }

    private var allowWriteSection: some View {
        Section {
            Toggle(isOn: $allowWrite) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppLocalized("Allow writes"))
                    Text(allowWrite
                         ? AppLocalized("AI, shell, and Files browser can modify files in this mount.")
                         : AppLocalized("This mount is exposed as read-only to protect it from accidental edits."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text(AppLocalized("Permissions"))
        } footer: {
            Text(AppLocalized("When off, the iSH shell and AI tools cannot create, edit, or delete files in this mount."))
        }
    }

    private var visibilitySection: some View {
        Section {
            Toggle(isOn: $visibleInFiles) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppLocalized("Show in Files app"))
                    Text(visibleInFiles
                         ? AppLocalized("This folder appears in Files → On My iPhone → Minis.")
                         : AppLocalized("This folder is hidden from the iOS Files app."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            if context.isReadOnlyFromFiles {
                Text(AppLocalized("Read-only from the Files app. The app itself can always read and write."))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text(AppLocalized("Files app"))
        }
    }

    private var browseSection: some View {
        Section {
            Button {
                showingBrowser = true
            } label: {
                Label {
                    Text(AppLocalized("Browse Files"))
                } icon: {
                    Image(systemName: CompatSymbol.resolve("folder.fill"))
                        .font(.system(size: 16))
                        .foregroundColor(.primary)
                        .frame(width: 25, height: 25)
                }
            }
            .buttonStyle(SettingsNavigationButtonStyle())
            .listRowInsets(EdgeInsets())
        }
    }

    private var unmountSection: some View {
        Section {
            CompatRoleButton(.destructive) {
                showingUnmountConfirm = true
            } label: {
                Label {
                    Text(AppLocalized("Unmount"))
                } icon: {
                    Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                        .font(.system(size: 16))
                        .foregroundColor(.primary)
                        .frame(width: 25, height: 25)
                }
            }
        }
    }

    // MARK: - Actions

    private func save() {
        switch context.kind {
        case .external:
            guard let id = context.externalMountId else { return }
            let manager = MountedFoldersManager.shared
            do {
                if nameChanged {
                    try manager.rename(id: id, to: nameText.trimmingCharacters(in: .whitespaces))
                }
                if allowWriteChanged {
                    manager.setUserAllowWrite(id: id, to: allowWrite)
                }
            } catch {
                errorText = error.localizedDescription
                return
            }
        case .shared:
            if visibilityChanged, let name = context.sharedFolderName {
                SharedFolderVisibility.setVisible(name, to: visibleInFiles)
                // Ask the FileProvider to re-enumerate so iOS Files reflects the change.
                signalFileProviderRoot()
            }
        }
        onDismiss()
        presentationModeEnvironment.wrappedValue.dismiss()
    }

    private func unmountExternal() {
        guard let id = context.externalMountId else { return }
        MountedFoldersManager.shared.remove(id: id)
        onDismiss()
        presentationModeEnvironment.wrappedValue.dismiss()
    }

    private func signalFileProviderRoot() {
        let domainIdentifier = NSFileProviderDomainIdentifier("com.openminis.app.files")
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            guard let domain = domains.first(where: { $0.identifier == domainIdentifier }) else {
                return
            }
            NSFileProviderManager(for: domain)?.signalEnumerator(for: .rootContainer) { _ in }
        }
    }
}
