import SwiftUI

private let logger = AppLogger(category: "Backup")

/// Details of one backup destination.
///
/// Reached by tapping a row in either destination list. Answers the questions a
/// row cannot: what exactly was configured, is it reachable right now, and what
/// is already stored there.
///
/// The password is deliberately NOT shown or offered for editing. It lives in
/// the Keychain and nothing needs to read it back — displaying it would create
/// a second place for it to leak from, to no benefit. Getting it wrong is
/// handled by removing the server and adding it again.
struct BackupDestinationDetailView: View {

    enum Target {
        case remote(RcloneRemoteStore.Remote)
        case folder(MountedFolderEntry)
    }

    let target: Target
    var onChanged: () -> Void

    @Environment(\.presentationMode) private var presentationMode

    @State private var isTesting = false
    @State private var testResult: String?
    @State private var testOK = false
    @State private var packages: [RcloneTransfer.RemotePackage] = []
    /// Starts TRUE: the listing is kicked off by the root `.compatTask` below,
    /// which runs after the first frame. Until it reports back, the "Backups
    /// Stored Here" section must read as loading — not briefly claim there are
    /// no backups before the scan has even asked.
    @State private var isLoadingPackages = true
    /// Live copy of the remote, so edits are reflected without leaving.
    @State private var edited: RcloneRemoteStore.Remote?
    @State private var showRename = false
    @State private var draftName = ""
    @State private var showFolderBrowser = false
    @State private var showDeleteConfirm = false
    @State private var showConnectionEditor = false
    @State private var errorText: String?
    /// [T-backup-remote-delete] Package awaiting delete confirmation. Held as
    /// the item itself (not a bool) so the alert can name the file and the
    /// action cannot be applied to a different row if the list reloads.
    @State private var pendingDelete: RcloneTransfer.RemotePackage?
    @State private var isDeleting = false

    /// [T-backup-folder-delete] The folder equivalent of `pendingDelete`, and
    /// separate from it because the two lists hold different types — a server
    /// package is an `RcloneTransfer.RemotePackage` addressed through rclone,
    /// a folder one is a `FoundPackage` with a real file URL.
    @State private var pendingFolderDelete: BackupDestinations.FoundPackage?
    /// Packages in the folder destination. Loaded in a `.task` rather than
    /// computed in `body`: the listing enumerates a mounted directory, which
    /// on a NAS or a cloud provider is real I/O, and doing that inside a view
    /// body blocks the main thread on every redraw.
    @State private var folderPackages: [BackupDestinations.FoundPackage] = []
    /// [T-backup-recognize-existing-packages] Scan state for a folder target:
    /// loading while the bookmark activates / directory enumerates, and a
    /// non-nil note when the folder has no usable URL so "unavailable" is not
    /// mistaken for "empty".
    /// Same as `isLoadingPackages`: loading is the first-paint state for a
    /// folder destination too. The scan is asynchronous and starts only after
    /// the static rows (Source / Can save backups / Added) have rendered.
    @State private var isLoadingFolderPackages = true
    @State private var folderUnavailableText: String?

    var body: some View {
        Form {
            switch target {
            case .remote(let r): remoteSections(r)
            case .folder(let f): folderSections(f)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // These MUST hang off the Form, not off a Section inside
        // remoteSections. That builder re-runs whenever the package list
        // finishes loading (isLoadingPackages / packages change), and a
        // presentation modifier attached to a view that gets rebuilt is torn
        // down with it — the sheet opened and then closed itself. Only
        // reproducible on FIRST entry, because that is when the load is still
        // in flight; afterwards the state had already settled.
        .compatAlert(AppLocalized("Rename Destination"), isPresented: $showRename,
            message: AppLocalized("Letters, numbers, - and _ only.")) {

            CompatAlertInput(AppLocalized("Name"), text: $draftName)
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Save")) {
                if let r = activeRemote { rename(r) } 
            }
        }
        .sheet(isPresented: $showConnectionEditor) {
            if let r = activeRemote {
                RcloneConnectionEditor(remote: r) { updated in
                    showConnectionEditor = false
                    edited = updated
                    onChanged()
                }
                .settingsNavigationResponse()
            }
        }
        .sheet(isPresented: $showFolderBrowser) {
            if let r = activeRemote {
                RcloneFolderBrowser(remote: r) { newPath in
                    showFolderBrowser = false
                    applyPath(r, newPath)
                }
                .settingsNavigationResponse()
            }
        }
        .compatConfirmationDialog(AppLocalized("Remove this destination?"),
                            isPresented: $showDeleteConfirm, titleVisibility: .visible,
            message: AppLocalized("Backups already on the server are not deleted.")) {

            CompatAlertAction(AppLocalized("Remove"), role: .destructive) {
                if let r = activeRemote {
                    RcloneRemoteStore.remove(name: r.name)
                    onChanged()
                    presentationMode.wrappedValue.dismiss()
                }

            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
        }
        // [T-backup-remote-delete] Deleting the FILE, not the destination.
        // `item:` rather than a bool so the message can name the package —
        // a list of `backup-<date>-<hex>.minisbak` all look alike, and the
        // user has to see which one they are about to lose.
        .alert(item: $pendingDelete) { pkg in
            Alert(
                title: Text(AppLocalized("Delete this backup file?")),
                // Names the file, states its size, and says plainly that the
                // data is gone. A list of near-identical package names makes
                // the wrong-row mistake easy, and the size is the cheapest
                // way to notice that the file about to go is the big one.
                message: Text(String(
                    format: AppLocalized("“%1$@” (%2$@) will be permanently deleted from this server. There is no trash to recover it from, and any data only in this backup will be lost. This cannot be undone."),
                    pkg.displayName,
                    ByteCountFormatter.string(fromByteCount: pkg.size, countStyle: .file))),
                primaryButton: .destructive(Text(AppLocalized("Delete Backup"))) {
                    Task { await deletePackage(pkg) }
                },
                secondaryButton: .cancel(Text(AppLocalized("Cancel")))
            )
        }
        // [T-backup-folder-delete] Same treatment for a folder destination.
        // Worded for a folder rather than a server, because "deleted from this
        // server" would be wrong for a local or iCloud Drive directory.
        .alert(item: $pendingFolderDelete) { pkg in
            Alert(
                title: Text(AppLocalized("Delete this backup file?")),
                message: Text(String(
                    format: AppLocalized("“%1$@” (%2$@) will be permanently deleted from this folder. There is no trash to recover it from, and any data only in this backup will be lost. This cannot be undone."),
                    pkg.url.lastPathComponent,
                    ByteCountFormatter.string(fromByteCount: pkg.size, countStyle: .file))),
                primaryButton: .destructive(Text(AppLocalized("Delete Backup"))) {
                    Task { await deleteFolderPackage(pkg) }
                },
                secondaryButton: .cancel(Text(AppLocalized("Cancel")))
            )
        }
        // [T-backup-detail-first-frame] ONE scan owner, attached to the Form
        // itself with an id that only depends on `target` (a `let`).
        //
        // The kickoff used to hang off `.compatTask` on the Section built by
        // remoteSections/folderSections. Those builders are re-entered every
        // time the scan writes its own state (`isLoading…`, `packages`,
        // `folderUnavailableText`), and the task sat in the middle of the
        // content it was mutating. Here the modifier is outside the `Form`'s
        // builder, so the id stays put across those redraws and the scan runs
        // exactly once per target. Nothing in `body` reads the disk or talks to
        // rclone: the rows paint from `target` alone, and `loadInitialPackages`
        // below yields once before starting any work.
        .compatTask(id: scanKey) { await loadInitialPackages() }
    }

    /// Identity of the single package scan this detail owns. Derived only from
    /// `target`, so state written by the scan cannot restart it.
    private var scanKey: String {
        switch target {
        case .remote(let r): return "remote:" + r.name
        case .folder(let f): return "folder:" + f.id.uuidString
        }
    }

    /// Starts the package listing for this destination.
    ///
    /// Only ever called from the root `.compatTask(id:)` above — never from
    /// `body` and never from an `onAppear`. `body` merely selects between a
    /// loading row and the already-loaded result, so the first frame with the
    /// static configuration rows never waits on Keychain reads, rclone's
    /// config sync, bookmark activation, or a directory enumeration. The
    /// `yield` gives that first frame a chance to commit before the async work
    /// begins; both branches then suspend before doing anything expensive
    /// (`loadPackages` hands the rclone call to a detached task,
    /// `loadFolderPackages` awaits `BackupDestinations.scanPackages`, which
    /// joins bookmark activation and enumerates on a detached task).
    private func loadInitialPackages() async {
        await Task.yield()
        switch target {
        case .remote(let r):
            await loadPackages(r)
        case .folder(let f):
            await loadFolderPackages(f)
        }
    }

    /// [T-backup-remote-delete] Remove one package from the server, then
    /// refresh so the list reflects the server rather than our assumption.
    private func deletePackage(_ pkg: RcloneTransfer.RemotePackage) async {
        guard let r = activeRemote else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            // [T-restore-list-sync-race] Awaited: see ServerPackageListView.reload().
            await RcloneRemoteStore.syncToRcloneAndWait()
            try await Task.detached(priority: .utility) {
                try RcloneTransfer.deletePackage(pkg, from: r)
            }.value
            await loadPackages(r)
        } catch {
            // Surfaced, not swallowed: a failed delete that silently drops the
            // row would tell the user the file is gone when it is still there.
            errorText = error.localizedDescription
        }
    }

    /// [T-backup-folder-delete] List the packages in a folder destination.
    ///
    /// Detached because enumerating a mounted directory is real I/O — the
    /// folder may be a NAS or a cloud provider that has to be woken — and this
    /// used to run synchronously inside `body`, blocking the main thread on
    /// every redraw of the screen.
    private func loadFolderPackages(_ f: MountedFolderEntry) async {
        // [T-backup-recognize-existing-packages] Same async scan as the restore
        // screen: waits for bookmark activation, retries once, enumerates on a
        // detached task (never in `body`, never on the main actor).
        isLoadingFolderPackages = true
        defer { isLoadingFolderPackages = false }
        let result = await BackupDestinations.scanPackages(folderId: f.id)
        folderPackages = result.packages
        folderUnavailableText = result.folderUnavailable
            ? AppLocalized("This folder isn't available right now.")
            : nil
    }

    /// [T-backup-folder-delete] Delete one package from a folder destination.
    ///
    /// Goes through `MountedFolderCoordinator.remove` rather than
    /// `FileManager.removeItem`: the file may live under a mount owned by a
    /// FileProvider, where an uncoordinated delete either fails or races the
    /// provider. `remove` also enforces the mount's writability, so a
    /// read-only destination reports an error instead of appearing to work.
    private func deleteFolderPackage(_ pkg: BackupDestinations.FoundPackage) async {
        guard case .folder(let f) = target else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            let url = pkg.url
            try await Task.detached(priority: .utility) {
                try MountedFolderCoordinator.remove(at: url)
            }.value
            await loadFolderPackages(f)
        } catch {
            // Surfaced, not swallowed: a failed delete that silently drops the
            // row would tell the user the file is gone when it is still there.
            errorText = error.localizedDescription
        }
    }

    /// The remote as it currently stands — the edited copy once something has
    /// been changed, otherwise the one this view was opened with.
    private var activeRemote: RcloneRemoteStore.Remote? {
        if let edited { return edited }
        if case .remote(let r) = target { return r }
        return nil
    }

    private var title: String {
        switch target {
        case .remote(let r): return r.name
        case .folder(let f): return f.name
        }
    }

    // MARK: - Server

    @ViewBuilder
    private func remoteSections(_ r: RcloneRemoteStore.Remote) -> some View {
        let current = edited ?? r
        Section {
            CompatLabeledContent("Type",
                           value: RcloneBackendCatalog.backend(for: current.backend)?.title
                           ?? current.backend.uppercased())
            // Name and folder are the two things a user actually revises
            // later — a destination gets renamed, or pointed at a different
            // directory on the same server. Both are editable in place;
            // the connection details below are not, because changing a host
            // or credential without re-running Connect would save a server
            // that was never proven to work.
            Button {
                draftName = current.name
                showRename = true
            } label: {
                CompatLabeledContent("Name") {
                    HStack(spacing: 6) {
                        Text(current.name).foregroundColor(.secondary)
                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
            }
            .buttonStyle(SettingsRowButtonStyle())
            .listRowInsets(EdgeInsets())

            Button {
                showFolderBrowser = true
            } label: {
                CompatLabeledContent("Backup folder") {
                    HStack(spacing: 6) {
                        Text(current.path.isEmpty ? "/" : "/\(current.path)")
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
            }
            .buttonStyle(SettingsNavigationButtonStyle())
            .listRowInsets(EdgeInsets())

            // Everything the user typed in, except the secret — and except
            // keys no longer part of the backend's form. A pre-existing SMB
            // remote still carries the `share` it was created with, but that
            // value is now stripped before rclone sees it, so displaying it
            // would state a setting that no longer has any effect.
            ForEach(current.params.sorted(by: { $0.key < $1.key })
                        .filter { isShownField($0.key, backend: current.backend) },
                    id: \.key) { k, v in
                CompatLabeledContent(fieldLabel(k, backend: current.backend), value: v)
            }
            CompatLabeledContent("Added", value: current.createdAt.compat14Formatted(date: .abbreviated,
                                                                       time: .shortened))

            // Address and credentials change in the real world — a NAS
            // moves, a password is rotated. Retyping the whole server for one
            // field is worse than editing it, so long as the result is
            // re-tested; the editor does that before saving.
            Button {
                showConnectionEditor = true
            } label: {
                Label {
                    Text(AppLocalized("Edit Connection…"))
                } icon: {
                    BackupActionIcon(systemName: "pencil", tint: .blue)
                }
            }
            .buttonStyle(SettingsNavigationButtonStyle())
            .listRowInsets(EdgeInsets())
        } header: {
            Text(AppLocalized("Configuration"))
        } footer: {
            Text(AppLocalized("Tap the name or folder to change them, or edit the connection to change the address and password."))
        }

        if let errorText {
            Section {
                Text(errorText).font(.footnote).foregroundColor(.red)
            }
        }

        Section {
            // The outcome is the TRAILING accessory of the button that produced
            // it, not a row of its own.
            //
            // As a separate row it carried its own status icon, so the section
            // showed two circular glyphs stacked in the leading column and the
            // result read as an independent item rather than as this button's
            // answer. On the trailing edge it lands where a settings row
            // states its current value, right beside the control, and the
            // section keeps one row per action.
            Button {
                Task { await test(r) }
            } label: {
                HStack {
                    Label {
                        Text(AppLocalized("Test Connection"))
                    } icon: {
                        BackupActionIcon(systemName: "bolt.fill", tint: .green)
                    }
                    Spacer(minLength: 8)
                    if isTesting {
                        ProgressView()
                    } else if testOK, let testResult {
                        // Text only — the leading badge already says which
                        // action this is, and the colour carries the outcome.
                        Text(testResult)
                            .font(.footnote)
                            .foregroundColor(.green)
                    }
                }
            }
            .buttonStyle(SettingsRowButtonStyle())
            .listRowInsets(EdgeInsets())
            .disabled(isTesting)

            // Failures stay on their own line. Success is one short word, but
            // a failure is the underlying rclone error — a full sentence that,
            // squeezed into the trailing edge, would wrap to several lines and
            // crush the button's own label. The thing that went wrong is also
            // what the user needs to read, so it gets the width.
            if !testOK, let testResult {
                Label(testResult, systemImage: CompatSymbol.resolve("exclamationmark.triangle.fill"))
                    .font(.footnote)
                    .foregroundColor(.orange)
            }

            // Sits here rather than at the bottom of the screen: the list of
            // stored backups below grows without limit, and a destructive
            // action that scrolls out of reach behind it is one the user
            // cannot find when they need it.
            CompatRoleButton(.destructive) {
                showDeleteConfirm = true
            } label: {
                Label {
                    Text(AppLocalized("Remove Destination"))
                } icon: {
                    BackupActionIcon(systemName: "trash.fill", tint: .red)
                }
            }
        } footer: {
            // Say what is NOT destroyed — otherwise "remove" next to a list of
            // stored backups reads as though it deletes them.
            Text(AppLocalized("Removing forgets this server and its password on this iPhone. Backups already stored on the server are left untouched."))
        }

        Section {
            if isLoadingPackages {
                HStack { ProgressView(); Text(AppLocalized("Loading…")).foregroundColor(.secondary) }
            } else if packages.isEmpty {
                Text(AppLocalized("No backups found here yet.")).foregroundColor(.secondary)
            } else {
                ForEach(packages) { p in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.displayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(detail(for: p))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    // [T-backup-remote-delete] Swipe to delete the file ON THE
                    // SERVER. Confirmed rather than immediate: unlike deleting
                    // a history record (which only forgets), this unlinks the
                    // object, and SMB / WebDAV / SFTP have no trash to undo it
                    // from. `allowsFullSwipe: false` so the gesture cannot
                    // complete without a deliberate tap on the button.
                    .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {

                        CompatSwipeAction(AppLocalized("Delete"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                            pendingDelete = p
                        }
                    }
                }
            }
        } header: {
            Text(AppLocalized("Backups Stored Here"))
        } footer: {
            // The gesture is invisible until tried, and what it does here is
            // irreversible — so it is stated rather than left to be
            // discovered by someone swiping to see what happens.
            if !packages.isEmpty {
                Text(AppLocalized("Swipe a backup left to delete it. Deleted backup files cannot be recovered."))
            }
        }
    }

    private func rename(_ r: RcloneRemoteStore.Remote) {
        errorText = nil
        do {
            edited = try RcloneRemoteStore.update(name: r.name, newName: draftName)
            onChanged()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func applyPath(_ r: RcloneRemoteStore.Remote, _ path: String) {
        errorText = nil
        do {
            edited = try RcloneRemoteStore.update(name: r.name, newPath: path)
            onChanged()
            Task { await loadPackages(edited ?? r) }
        } catch {
            errorText = error.localizedDescription
        }
    }

    // MARK: - Folder

    @ViewBuilder
    private func folderSections(_ f: MountedFolderEntry) -> some View {
        Section {
            CompatLabeledContent("Source", value: f.sourceDisplayName)
            CompatLabeledContent("Can save backups",
                           value: f.effectiveWritable ? AppLocalized("Yes")
                                                      : AppLocalized("No"))
            CompatLabeledContent("Added", value: f.createdAt.compat14Formatted(date: .abbreviated,
                                                                 time: .shortened))
        } header: {
            Text(AppLocalized("Configuration"))
        } footer: {
            // Says where the folder really lives, since the same row could be
            // a local directory or a server mounted in Files.
            Text(AppLocalized("Folders come from the Files app — on this iPhone, iCloud Drive, or a connected server."))
        }

        Section {
            if isLoadingFolderPackages && folderPackages.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(AppLocalized("Looking for backups…")).foregroundColor(.secondary)
                }
            } else if folderPackages.isEmpty, let folderUnavailableText {
                Text(folderUnavailableText).foregroundColor(.secondary)
            } else if folderPackages.isEmpty {
                Text(AppLocalized("No backups found here yet.")).foregroundColor(.secondary)
            } else {
                ForEach(folderPackages) { p in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(ByteCountFormatter.string(fromByteCount: p.size, countStyle: .file)) · \(p.modified.compat14Formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    // [T-backup-folder-delete] Swipe to delete the file in the
                    // folder, matching the server list above — a user who has
                    // learned the gesture on one destination should not find
                    // it missing on the other. Same safeguards: confirmed by
                    // name, and `allowsFullSwipe: false` so the gesture cannot
                    // complete without a deliberate tap on the button.
                    .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {

                        CompatSwipeAction(AppLocalized("Delete"), systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                            pendingFolderDelete = p
                        }
                    }
                }
            }
        } header: {
            Text(AppLocalized("Backups Stored Here"))
        } footer: {
            // The gesture is invisible until tried, and what it does here is
            // irreversible — so it is stated rather than left to be
            // discovered by someone swiping to see what happens.
            if !folderPackages.isEmpty {
                Text(AppLocalized("Swipe a backup left to delete it. Deleted backup files cannot be recovered."))
            }
        }
    }

    // MARK: - Actions

    private func test(_ r: RcloneRemoteStore.Remote) async {
        isTesting = true
        testResult = nil
        defer { isTesting = false }
        // [T-restore-list-sync-race] Awaited: see ServerPackageListView.reload().
        await RcloneRemoteStore.syncToRcloneAndWait()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try RcloneBridge.rpc("operations/list",
                                     ["fs": RcloneRemoteStore.fsSpec(for: r),
                                      "remote": r.path])
            }.value
            testOK = true
            testResult = AppLocalized("Connected.")
        } catch {
            testOK = false
            testResult = error.localizedDescription
        }
    }

    private func loadPackages(_ r: RcloneRemoteStore.Remote) async {
        isLoadingPackages = true
        defer { isLoadingPackages = false }
        // [T-restore-list-sync-race] Awaited: see ServerPackageListView.reload().
        await RcloneRemoteStore.syncToRcloneAndWait()
        packages = (try? await Task.detached(priority: .utility) {
            try RcloneTransfer.listPackages(remote: r)
        }.value) ?? []
    }

    private func detail(for p: RcloneTransfer.RemotePackage) -> String {
        let size = ByteCountFormatter.string(fromByteCount: p.size, countStyle: .file)
        var parts = [size]
        if let m = p.modified {
            parts.append(m.compat14Formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    /// rclone's parameter names are terse; show the label the user actually saw
    /// when adding the server.
    private func fieldLabel(_ key: String, backend: String) -> String {
        RcloneBackendCatalog.backend(for: backend)?
            .fields.first { $0.key == key }?.label ?? key
    }

    /// Whether a stored param still corresponds to a field of this backend.
    ///
    /// Params outlive the form: removing a field leaves the key in every
    /// remote already saved with it. Those rows would otherwise render with
    /// the raw rclone key as their label and imply a live setting.
    private func isShownField(_ key: String, backend: String) -> Bool {
        RcloneBackendCatalog.backend(for: backend)?
            .fields.contains { $0.key == key } ?? true
    }
}

// MARK: - Folder browser (re-pointing an existing destination)

/// Browse a configured remote and pick a different backup folder.
///
/// The add-server flow has its own browser embedded in its step sequence;
/// this is the same job for a server that already exists, which is why it is
/// a standalone sheet rather than a reuse of that view — that one is bound to
/// the multi-step "connectedRemote" state and cannot be entered part-way.
struct RcloneFolderBrowser: View {
    let remote: RcloneRemoteStore.Remote
    /// Show files alongside folders.
    ///
    /// Off when choosing a DESTINATION: a backups directory on a NAS can hold
    /// hundreds of files, and every one of them is an un-tappable row pushing
    /// the folders the user is actually navigating off the screen. On when
    /// choosing a FILE (picking a package to restore), where the files are
    /// the point.
    var showsFiles: Bool = false
    var onPicked: (String) -> Void

    @Environment(\.presentationMode) private var presentationMode

    @State private var currentDir = ""
    @State private var entries: [Entry] = []
    @State private var isListing = false
    @State private var errorText: String?
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    struct Entry: Identifiable {
        var id: String { path }
        let name: String
        let path: String
        let isDir: Bool
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    if !currentDir.isEmpty {
                        Button {
                            let parent = (currentDir as NSString).deletingLastPathComponent
                            Task { await list(parent == "." ? "" : parent) }
                        } label: {
                            Label(LKey("Up one level"), systemImage: CompatSymbol.resolve("arrow.up.left"))
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                    if isListing {
                        HStack { ProgressView(); Text(AppLocalized("Loading…")).foregroundColor(.secondary) }
                    } else if visibleEntries.isEmpty {
                        Text(showsFiles ? "This folder is empty."
                                        : "No folders here.")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(visibleEntries) { e in
                            if e.isDir {
                                Button {
                                    Task { await list(e.path) }
                                } label: {
                                    HStack {
                                        Label(e.name, systemImage: CompatSymbol.resolve("folder.fill"))
                                        Spacer()
                                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                                            .font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                                    }
                                }
                                .buttonStyle(SettingsRowButtonStyle())
                                .listRowInsets(EdgeInsets())
                            } else {
                                Label(e.name, systemImage: CompatSymbol.resolve("doc"))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(currentDir.isEmpty ? "/" : "/\(currentDir)")
                                .font(.footnote.weight(.medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .compatBackground(Color(.secondarySystemFill), in: Capsule())
                        }
                        Button {
                            newFolderName = ""
                            showNewFolder = true
                        } label: {
                            Label(LKey("New Folder"), systemImage: CompatSymbol.resolve("folder.badge.plus"))
                                .labelStyle(.iconOnly)
                                .font(.body)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isListing)
                    }
                    .textCase(nil)
                }

            }
            .backupHUD($errorText)
            .navigationTitle(LKey("Backup Folder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalized("Save Here")) { onPicked(currentDir) }
                        .disabled(isListing)
                }
            }
            .compatAlert(AppLocalized("New Folder"), isPresented: $showNewFolder,
                message: "Created inside \(currentDir.isEmpty ? "/" : "/" + currentDir).") {

                CompatAlertInput(AppLocalized("Folder name"), text: $newFolderName)
                CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                    newFolderName = "" 
                }
                CompatAlertAction(AppLocalized("Create")) {
                    Task { await createFolder() } 
                }
            }
            // Start where the destination currently points, so "change the
            // folder" begins from the folder in use rather than the root.
            .compatTask { await list(remote.path) }
        }
    }

    /// Folders first; files only when the caller asked for them.
    private var visibleEntries: [Entry] {
        showsFiles ? entries : entries.filter(\.isDir)
    }

    private func list(_ dir: String) async {
        isListing = true
        errorText = nil
        defer { isListing = false }
        let r = remote
        do {
            let out = try await Task.detached(priority: .userInitiated) {
                try RcloneBridge.rpc("operations/list",
                                     ["fs": RcloneRemoteStore.fsSpec(for: r), "remote": dir])
            }.value
            entries = ((out["list"] as? [[String: Any]]) ?? []).compactMap { e in
                guard let name = e["Name"] as? String else { return nil }
                return Entry(name: name,
                             path: dir.isEmpty ? name : "\(dir)/\(name)",
                             isDir: (e["IsDir"] as? Bool) ?? false)
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
            currentDir = dir
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func createFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        newFolderName = ""
        guard !name.isEmpty else { return }
        guard !name.contains("/") else {
            errorText = AppLocalized("A folder name can't contain “/”.")
            return
        }
        // The top level of an SMB remote is its list of SHARES, and a share
        // can't be created over the protocol — rclone's mkdir there reports
        // success and makes nothing, after which navigating "into" it shows an
        // empty folder that vanishes on the next listing. Say so instead.
        guard !(remote.backend == "smb" && currentDir.isEmpty) else {
            errorText = AppLocalized("New folders go inside a shared folder. Open one first, then add a folder in it.")
            return
        }
        let path = currentDir.isEmpty ? name : "\(currentDir)/\(name)"
        let r = remote
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try RcloneBridge.rpc("operations/mkdir", [
                    "fs": RcloneRemoteStore.fsSpec(for: r), "remote": path,
                ])
            }.value
            await list(path)
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Connection editor

/// Edit an existing server's address and password.
///
/// Saving runs a connection test FIRST and refuses to persist values that
/// don't work. That is the whole reason editing was withheld at first: a
/// server whose host was changed to something wrong looks configured and then
/// fails at backup time, far from the edit that caused it. Testing before
/// saving removes the objection instead of removing the capability.
///
/// The password field starts empty and is only written when something is
/// typed — leaving it alone keeps the stored credential, which is what a user
/// changing only a hostname expects. Clearing it explicitly (via the toggle)
/// is how a server becomes anonymous.
struct RcloneConnectionEditor: View {
    let remote: RcloneRemoteStore.Remote
    var onSaved: (RcloneRemoteStore.Remote?) -> Void

    @Environment(\.presentationMode) private var presentationMode

    @State private var values: [String: String] = [:]
    @State private var secret = ""
    @State private var clearSecret = false
    @State private var isTesting = false
    @State private var errorText: String?

    private var backend: RcloneBackendCatalog.Backend? {
        RcloneBackendCatalog.backend(for: remote.backend)
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                if let b = backend {
                    Section {
                        ForEach(b.fields.filter { !$0.isSecret }) { f in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(f.label)
                                        .font(.footnote.weight(.medium))
                                        .foregroundColor(.secondary)
                                    if f.isOptional {
                                        Text(AppLocalized("Optional"))
                                            .font(.caption2)
                                            .foregroundColor(Color(UIColor.tertiaryLabel))
                                    }
                                }
                                TextField(f.placeholder.isEmpty ? f.label : f.placeholder,
                                          text: binding(for: f.key))
                                    .autocorrectionDisabled()
                                    .compat14TextInputAutocapitalization(.never)
                                    .keyboardType(keyboardType(f.keyboard))
                                if !f.hint.isEmpty {
                                    Text(f.hint)
                                        .font(.caption)
                                        .foregroundColor(Color(UIColor.tertiaryLabel))
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text(AppLocalized("Connection"))
                    }

                    if b.fields.contains(where: \.isSecret) {
                        Section {
                            SecureField(AppLocalized("New password"), text: $secret)
                                .textContentType(.password)
                                .disabled(clearSecret)
                            Toggle(AppLocalized("No password (anonymous)"), isOn: $clearSecret.animation())
                        } header: {
                            Text(AppLocalized("Password"))
                        } footer: {
                            Text(clearSecret
                                 ? "The stored password will be removed."
                                 : "Leave blank to keep the current password.")
                        }
                    }
                }

                if let errorText {
                    Section {
                        Text(errorText).font(.footnote).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle(LKey("Edit Connection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalized("Cancel")) { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isTesting {
                        ProgressView()
                    } else {
                        Button(AppLocalized("Save")) { Task { await save() } }
                    }
                }
            }
            .onAppear { values = remote.params }
        }
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }

    /// Apply, then verify. On failure the previous configuration is put back,
    /// so a failed edit leaves a working destination rather than a broken one.
    private func save() async {
        isTesting = true
        errorText = nil
        defer { isTesting = false }

        let previousParams = remote.params
        do {
            let updated = try RcloneRemoteStore.update(
                name: remote.name,
                newParams: values,
                newSecret: clearSecret ? "" : (secret.isEmpty ? nil : secret))
            guard let updated else { presentationMode.wrappedValue.dismiss(); return }

            _ = try await Task.detached(priority: .userInitiated) {
                try RcloneBridge.rpc("operations/list", [
                    "fs": RcloneRemoteStore.fsSpec(for: updated),
                    "remote": updated.path,
                ])
            }.value
            onSaved(updated)
            presentationMode.wrappedValue.dismiss()
        } catch {
            // Roll the connection fields back; the secret is left as typed
            // because re-entering it is the more likely intent after a
            // failure, and it cannot be read back to restore anyway.
            _ = try? RcloneRemoteStore.update(name: remote.name, newParams: previousParams)
            errorText = AppLocalized("Couldn't connect with these settings, so they weren't saved. \(error.localizedDescription)")
        }
    }

    private func keyboardType(_ k: RcloneBackendCatalog.Field.KeyboardKind) -> UIKeyboardType {
        switch k {
        case .default: return .default
        case .url: return .URL
        case .numeric: return .numberPad
        case .email: return .emailAddress
        }
    }
}
