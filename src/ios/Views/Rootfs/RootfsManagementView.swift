//
//  RootfsManagementView.swift
//  MinisApp
//
//  UI for managing rootfs (reset, backup, restore)
//

import SwiftUI
import UniformTypeIdentifiers

struct RootfsManagementView: View {
    @ObservedObject private var rootfsMaintenance = RootfsMaintenanceGate.shared
    @StateObject private var viewModel = RootfsManagementViewModel()
    @State private var showFileBrowser = false
    @State private var showRootfsActions = false
    @State private var rootfsActionAfterDismiss: (() -> Void)?
    @State private var showMinisDevFileImporter = false

    var body: some View {
        List {
            if rootfsMaintenance.isActive {
                Section {
                    Label(AppLocalized("RootFS Maintenance Mode"), systemImage: CompatSymbol.resolve("wrench.and.screwdriver.fill"))
                        .foregroundColor(.green)
                    Text(AppLocalized("Linux is not running. Reset, backup, restore, or install RootFS now. After Reset & Backup, install RootFS before restoring the saved /root data."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(AppLocalized("Exit Maintenance Mode")) {
                        rootfsMaintenance.exit()
                        NotificationCenter.default.post(name: .rootfsMaintenanceExited, object: nil)
                    }
                }
            }
            Section(header: Text(LKey("Status"))) {
                HStack {
                    // The label used to be a hardcoded Text("Installed"), which
                    // read as a claim rather than a field name: with no rootfs
                    // present the row said "Installed ❌", contradicting both the
                    // icon and the "Install Rootfs" action right below it. Use a
                    // neutral field name and put the state in the value.
                    Text(AppLocalized("Status"))
                    Spacer()
                    Text(AppLocalized(key: viewModel.isInstalled ? "Installed" : "Not Installed"))
                        .foregroundColor(.secondary)
                    Image(systemName: CompatSymbol.resolve(viewModel.isInstalled ? "checkmark.circle.fill" : "xmark.circle.fill"))
                        .foregroundColor(viewModel.isInstalled ? .green : .red)
                }

                if viewModel.isInstalled {
                    HStack {
                        Text(AppLocalized("Size"))
                        Spacer()
                        if viewModel.rootfsSize > 0 {
                            Text(viewModel.formattedSize)
                                .foregroundColor(.secondary)
                        } else {
                            ProgressView()
                                .compatControlSize(.small)
                        }
                    }

                    HStack {
                        Text(AppLocalized("Path"))
                        Spacer()
                        Text(viewModel.rootfsPath)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            if viewModel.isInstalled {
                Section(header: Text(LKey("Browse"))) {
                    Button(action: { showFileBrowser = true }) {
                        Label {
                            Text(AppLocalized("Browse Files"))
                        } icon: {
                            Image(systemName: CompatSymbol.resolve("folder.fill"))
                                .font(.system(size: 9))
                                .foregroundColor(.white)
                                .frame(width: 25, height: 25)
                                .compatBackground(.blue, in: Circle())
                        }
                    }
                }

                MirrorsSectionView()
            }

            // [T-ios-aojit] AOT-compiled JIT images for the Shell Container.
            if viewModel.isInstalled {
                AOJITSettingsSection()
            }

            // [T-runtime-jit-gating] Runtime JIT — the same section Settings ›
            // Tools hosts, so both pages edit one stored mode and there is no
            // second state to keep in sync.
            if viewModel.isInstalled {
                RuntimeJITSettingsSection()
            }

            // [T-minisdev-rootfs-install] Independent from AOJIT: this is a
            // personal device-side Theos/SDK environment, not an Alpine package
            // manager and not an AOT switch.
            if viewModel.isInstalled || viewModel.isMinisDevOperation || viewModel.hasAnyRootHideMinisDevCopy
                || viewModel.isCheckingMinisDevState || !viewModel.isRootHideTargetResolved {
                minisDevSection
            }

            // [T-r15-dns-dedup] Shell Container DNS has a single home in
            // Settings › Network (ContainerDnsSettingsView). The RootFS page
            // no longer embeds the same control a second time.

            Section(header: Text(LKey("Actions"))) {
                if !viewModel.isInstalled {
                    Button(action: { viewModel.beginRootfsAction(.install) }) {
                        Label(AppLocalized("Install Rootfs"), systemImage: CompatSymbol.resolve("arrow.down.circle.fill"))
                    }
                    .disabled(viewModel.isProcessing)
                }

                Button(action: { showRootfsActions = true }) {
                    Label(AppLocalized("Reset or Restore Linux Data"),
                          systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath"))
                }
                .disabled(viewModel.isProcessing)
                .sheet(isPresented: $showRootfsActions, onDismiss: {
                    let action = rootfsActionAfterDismiss
                    rootfsActionAfterDismiss = nil
                    action?()
                }) {
                    rootfsActionSelector
                }

                // R19.5: moved out of the MinisDev card into the page's Actions
                // section. When Linux is already mounted this is the real first
                // step before offering the archive picker: arm the maintenance
                // gate, then let the user relaunch. Behaviour and the
                // in-flight lock are unchanged.
                if minisDevNeedsColdLaunch {
                    Button {
                        armMinisDevColdLaunch()
                    } label: {
                        Label(AppLocalized("Prepare Maintenance Launch for MinisDev"),
                              systemImage: CompatSymbol.resolve("clock.arrow.circlepath"))
                    }
                    .disabled(minisDevControlsDisabled)
                }

                if !viewModel.isInstalled {
                    Text(AppLocalized("Install Rootfs before running Linux tools or managing a MinisDev RootFS copy."))
                        .font(.caption).foregroundColor(.secondary)
                }
                if viewModel.requiresMaintenanceForRootfsActions {
                    // [T-rootfs-cold-restart-footnote] This was a
                    // DisclosureGroup labelled "Why is a cold restart
                    // required?" — an extra tap to read a sentence, and a
                    // control that looked like an action. The user asked for it
                    // to read like the other explanatory footnotes on this page
                    // (the Info section's small grey lines), so it is one now:
                    // a short cause, then the instruction, both caption2.
                    Text(AppLocalized("Linux is mounted in this process, so these operations wait for the next launch."))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(AppLocalized("Force-quit Minis in the app switcher and reopen it within 10 minutes; the queued operation runs once. Minis cannot restart itself."))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let queued = viewModel.pendingMaintenanceOperation {
                    Label(String(format: AppLocalized("Queued for the next launch: %@"), queued.localizedTitle),
                          systemImage: CompatSymbol.resolve("clock.arrow.circlepath"))
                        .font(.caption)
                        .foregroundColor(.green)
                    Text(AppLocalized("Force-quit Minis in the app switcher, then open it again within 10 minutes."))
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                if viewModel.hasBackup && !viewModel.isInstalled {
                    Text(AppLocalized("Install Rootfs again before restoring the saved user data."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if viewModel.isProcessing {
                Section {
                    HStack {
                        ProgressView()
                        Text(viewModel.statusMessage)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let message = viewModel.resultMessage {
                Section {
                    Text(message)
                        .font(.callout)
                        .foregroundColor(viewModel.lastOperationSuccess ? .green : .red)
                }
            }

            Section(header: Text(LKey("Info"))) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(AppLocalized("About Rootfs"))
                        .font(.headline)

                    // [T-rootfs-info-intro] The three one-line bullets that
                    // repeated reset/backup/restore used to live here. The
                    // fourth pass moved those operations into a selector that
                    // explains each one at the point of use, so this section
                    // repeating them was duplication — and the user asked for
                    // an introduction instead. What is left answers "what is
                    // this thing" rather than "what do the buttons do".
                    Text(AppLocalized("The RootFS is the Alpine Linux filesystem this app runs Linux tools in. It lives inside Minis, so removing the app removes it too, and it is separate from iOS itself — nothing written here can change or break the device's own system."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(AppLocalized("Programs you install, files you create and packages you add all live inside that filesystem. RootFS Reset and Restore operate on it only; your chats, skills and settings are stored separately and are never touched by them."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Rootfs Management"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // [T-rootfs-management-first-paint] Not `force`: the cached scan
            // paints immediately, and a real rescan only happens when something
            // actually changed it (an operation, or the explicit refresh below).
            viewModel.refresh()
            viewModel.automaticallyInstallRootfsOnFirstAppearance()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // Foregrounding does NOT re-scan the hidden root: the device log
            // showed the identical discovery failure repeating across
            // 23:01–23:19 for exactly this reason.
            viewModel.refresh()
        }
        .onDisappear {
            viewModel.discardPendingMinisDevArchiveIfIdle()
        }
        .compatAlert(AppLocalized("Reset Rootfs?"), isPresented: $viewModel.showResetConfirmation,
            message: AppLocalized("This deletes the entire RootFS and all data. If iSH has been opened in this app process, quit and relaunch Minis, then reset before opening a chat or terminal. Restart again after reset to reinstall.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Reset"), role: .destructive) {
                viewModel.resetRootfs(keepUserData: false)

            }
        }
        .compatAlert(AppLocalized("Reset with Backup?"), isPresented: $viewModel.showResetWithBackupConfirmation,
            message: AppLocalized("This copies /root to persistent app storage, then resets RootFS. Reinstall RootFS before restoring the backup. If iSH has been opened, relaunch Minis and reset before opening a chat or terminal.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Reset & Backup"), role: .destructive) {
                viewModel.resetRootfs(keepUserData: true)

            }
        }
        .sheet(isPresented: $showFileBrowser) {
            CompatNavigationStack {
                FileBrowserView(rootPath: RootfsManager.shared.dataPath, rootLabel: "/")
            }
        }
        // [T-rootfs-maintenance-pending] The confirmation a tap gets while the
        // kernel is mounted. Not a silent disable, and not a promise that the
        // app restarts itself: it queues the operation and says who relaunches.
        .compatAlert(AppLocalized("Queue for the next launch?"),
                     isPresented: Binding(
                        get: { viewModel.maintenanceQueuePrompt != nil },
                        set: { if !$0 { viewModel.maintenanceQueuePrompt = nil } }),
                     message: viewModel.maintenanceQueuePrompt.map { viewModel.maintenanceQueuePromptMessage(for: $0) } ?? "") {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                viewModel.maintenanceQueuePrompt = nil
            }
            CompatAlertAction(AppLocalized("Queue Operation")) {
                viewModel.queueRootfsMaintenanceOperation()
            }
        }
         .fileImporter(isPresented: $showMinisDevFileImporter,
                      allowedContentTypes: minisDevArchiveContentTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { viewModel.importMinisDevArchive(from: url) }
            case .failure(let error):
                viewModel.showMinisDevError(error.localizedDescription)
            }
        }
        .compatAlert(viewModel.minisDevConfirmationTitle,
                     isPresented: $viewModel.showMinisDevDeployConfirmation,
                     message: viewModel.minisDevConfirmationMessage) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                viewModel.discardPendingMinisDevArchive()
            }
            if viewModel.minisDevIsManaged {
                CompatAlertAction(AppLocalized("Replace"), role: .destructive) {
                    viewModel.confirmMinisDevReplacement()
                }
            } else {
                CompatAlertAction(AppLocalized("Deploy")) {
                    viewModel.confirmMinisDevReplacement()
                }
            }
        }
         .compatAlert(AppLocalized("Remove MinisDev Environment?"),
                      isPresented: $viewModel.showMinisDevRemoveConfirmation,
                      message: AppLocalized("Only the Minis-managed Linux /root/MinisDev directory inside the current RootFS will be removed. Other files in /root and any RootHide Documents copy will be left untouched.")) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            CompatAlertAction(AppLocalized("Remove"), role: .destructive) {
                viewModel.removeMinisDevEnvironment()
            }
        }
        // [T-minisdev-roothide-removal] Explicit confirmation for the ONE
        // destructive action that reaches outside this app's RootFS. The body
        // names the detected kind and the exact directory; the destructive
        // label repeats it rather than a generic "Remove".
        .compatAlert(viewModel.rootHideRemovalConfirmationTitle,
                     isPresented: $viewModel.showRootHideRemovalConfirmation,
                     message: viewModel.rootHideRemovalConfirmationMessage) {
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {}
            CompatAlertAction(AppLocalized("Remove Copy"), role: .destructive) {
                viewModel.removeRootHideMinisDevCopy()
            }
        }
    }

    /// A single entry point keeps the Actions section simple, while the
    /// descriptions make the consequences of each Linux-data operation clear.
    private var rootfsActionSelector: some View {
        CompatNavigationStack {
            List {
                Section {
                    Button(action: {
                        rootfsActionAfterDismiss = {
                            viewModel.beginRootfsAction(.reset(keepUserData: false))
                        }
                        showRootfsActions = false
                    }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(AppLocalized("Reset Rootfs"), systemImage: CompatSymbol.resolve("arrow.clockwise"))
                            Text(AppLocalized("Delete the entire Linux filesystem and restore factory state. All files in /root and installed packages will be lost."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isProcessing)

                    Button(action: {
                        rootfsActionAfterDismiss = {
                            viewModel.beginRootfsAction(.reset(keepUserData: true))
                        }
                        showRootfsActions = false
                    }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(AppLocalized("Reset & Backup User Data"), systemImage: CompatSymbol.resolve("archivebox.fill"))
                            Text(AppLocalized("Back up /root to app storage first, then reset the Linux filesystem. You can restore that data later."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isProcessing)

                    Button(action: {
                        rootfsActionAfterDismiss = {
                            viewModel.beginRestoreRootfsAction()
                        }
                        showRootfsActions = false
                    }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(AppLocalized("Restore User Data"), systemImage: CompatSymbol.resolve("arrow.up.circle.fill"))
                            Text(AppLocalized("Restore /root from the most recent backup. A backup must already exist."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isProcessing || !viewModel.hasBackup)
                    .opacity(viewModel.hasBackup ? 1 : 0.55)
                }
            }
            .compatInsetGroupedList()
            .navigationTitle(AppLocalized("Choose a RootFS operation"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { showRootfsActions = false }
                }
            }
        }
    }

    /// [T-minisdev-generic-archive] What the Files picker lets the user select.
    ///
    /// `.data` alone already covers "any file", but it makes the picker look
    /// like it has no opinion. Listing the archive types keeps `.tar.xz`/`.tar`
    /// visible on iOS builds that map them, and `.data` stays as the catch-all
    /// because the DECISION is made from the file's bytes — the extension never
    /// gates the feature.
    private var minisDevArchiveContentTypes: [UTType] {
        var types: [UTType] = [.zip, .gzip, .data]
        if let xz = UTType(filenameExtension: "xz") { types.insert(xz, at: 2) }
        if let tar = UTType(filenameExtension: "tar") { types.insert(tar, at: 3) }
        if let tgz = UTType(filenameExtension: "tgz") { types.insert(tgz, at: 4) }
        return types
    }

    // MARK: - MinisDev card
    //
    // [T-rootfs-ui-minisdev-card] Second device pass. The card used to say the
    // same failure twice — once as an orange section footer, once inside the
    // body — with a wall of grey caption paragraphs in between, and Files /
    // HTTPS / Download were `disabled` unless every prerequisite held, so on a
    // device where they did not the whole action area looked broken and
    // answered no tap at all.
    //
    // [T-minisdev-visible-actions] 原先将 URL、下载和移除藏在“高级”里，
    // 用户进入页面无法发现这些操作。现在直接显示控件，长说明统一放到下方小字，
    // 仍由原有条件与确认弹窗保护所有操作。

    private var minisDevSection: some View {
        // [T-minisdev-header-casing] "MinisDev环境构建" keeps the product's own
        // casing. A List section header is uppercased by the inset-grouped
        // style, which turned it into "MINISDEV 构建环境"; `.textCase(nil)` is
        // the supported opt-out and matches the other headers in the app that
        // pin their case (ContentView+SectionHeaders, ModelPicker).
        Section(header: Text(LKey("MinisDev Build Environment")).textCase(nil),
                footer: VStack(alignment: .leading, spacing: 5) {
                    if let notice = viewModel.minisDevNotice,
                       !(minisDevNeedsColdLaunch && notice.message == AppLocalized("To deploy or remove this environment, relaunch Minis and open Rootfs Management before opening a chat; the Linux RootFS is already mounted in this process.")) {
                        Text(notice.message)
                            .font(.caption2)
                            .foregroundColor(notice.tone.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if minisDevNeedsColdLaunch {
                        Text(AppLocalized("To deploy or remove this environment, relaunch Minis and open Rootfs Management before opening a chat; the Linux RootFS is already mounted in this process."))
                            .font(.caption2)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    minisDevDetails
                }, content: {
                     minisDevStatusRow

                     Button {
                         beginMinisDevFileImport()
                     } label: {
                         Label(AppLocalized("Choose MinisDev from Files"),
                               systemImage: CompatSymbol.resolve("doc.badge.arrow.up"))
                     }
                     .disabled(minisDevControlsDisabled)

                     minisDevURLField
                     Button {
                         viewModel.downloadMinisDevFromURL()
                     } label: {
                         Label(AppLocalized("Download and Deploy"),
                               systemImage: CompatSymbol.resolve("arrow.down.circle"))
                     }
                     .disabled(minisDevControlsDisabled)

                     if viewModel.minisDevIsManaged {
                         CompatRoleButton(.destructive) {
                             beginMinisDevRemoval()
                         } label: {
                             Label(AppLocalized(key: viewModel.hasAnyRootHideMinisDevCopy ? "Remove RootFS MinisDev Copy" : "Remove MinisDev Environment"),
                                   systemImage: CompatSymbol.resolve("trash"))
                         }
                         .disabled(minisDevControlsDisabled)
                     }

                     if viewModel.minisDevRootHideRemovalPlan != nil {
                         CompatRoleButton(.destructive) {
                             viewModel.showRootHideRemovalConfirmation = true
                         } label: {
                             Label(AppLocalized(viewModel.minisDevHasLegacyRootHideCopy
                                                ? "Remove Legacy RootHide Documents Copy"
                                                : "Remove RootHide Documents Copy"),
                                   systemImage: CompatSymbol.resolve("trash.slash"))
                         }
                         .disabled(viewModel.isProcessing || viewModel.isMinisDevOperation)
                     }

                     if let archiveName = viewModel.minisDevArchiveName {
                         Text(String(format: AppLocalized("Selected: %@"), archiveName))
                             .font(.caption2)
                             .foregroundColor(.secondary)
                             .lineLimit(2)
                     }
                     if viewModel.isMinisDevOperation {
                         minisDevProgressRow
                     }
         })
    }

    /// Compact label/value row; exceptional detail stays in the footer.
    private var minisDevStatusRow: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(AppLocalized("Status"))
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(viewModel.minisDevStateText)
                .font(.footnote)
                .foregroundColor(minisDevStatusColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var minisDevStatusColor: Color {
        if viewModel.hasBothMinisDevCopies || viewModel.minisDevHasHiddenConflict
            || viewModel.minisDevHasLegacyRootHideCopy || !viewModel.isRootHideTargetResolved {
            return .orange
        }
        switch viewModel.minisDevState {
        case .installed: return .green
        case .unmanagedConflict, .invalidManaged: return .orange
        case .absent: return .secondary
        }
    }

    /// URL 直接展示；采用随明暗模式适配的系统背景，避免灰黑填充盖过占位文字。
    private var minisDevURLField: some View {
        VStack(alignment: .leading, spacing: 5) {
            // URL is an acronym in every supported language. Keep it verbatim:
            // the existing catalog entry is intentionally "URL" for zh-Hans/
            // zh-Hant too, whereas MinisDevLocalizationTests requires Han
            // characters for every non-English AppLocalized call site.
            Text(verbatim: "URL")
                .font(.caption2)
                .foregroundColor(.secondary)
            TextField(AppLocalized("MinisDev remote link"),
                      text: $viewModel.minisDevDownloadURL)
                .compat14TextInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(.footnote, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .foregroundColor(.primary)
                .compatBackground(Color(UIColor.secondarySystemBackground),
                                  in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .disabled(minisDevControlsDisabled)
        }
    }

    private var minisDevProgressRow: some View {
        HStack(spacing: 12) {
            if let fraction = viewModel.minisDevProgress {
                ProgressView(value: fraction)
                    .frame(maxWidth: 130)
            } else {
                ProgressView()
                    .compatControlSize(.small)
            }
            Text(viewModel.minisDevStatusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            CompatRoleButton(.cancel, AppLocalized("Cancel")) {
                viewModel.cancelMinisDevOperation()
            }
            .font(.caption)
        }
    }

    /// 参考说明与主机工具信息放在区块下方；状态阻断原因只由 minisDevNotice 展示一次。
    @ViewBuilder
    private var minisDevDetails: some View {
        Text(AppLocalized("Imports environment.zip or MinisDevOfflineKit.tar.gz from Files. A ZIP is searched for the unique pinned kit archive; its SHA-256 is verified before deployment. The canonical build environment is Linux /root/MinisDev in this RootFS. A verified legacy RootHide Documents copy is detected to avoid duplicate deployment. RootFS Reset deletes the canonical copy; keep the original archive outside RootFS. The included SDK is for personal use; do not upload it publicly."))
            .font(.caption2)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if viewModel.hasBothMinisDevCopies {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppLocalized("RootHide Documents"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(viewModel.rootHideMinisDevStateText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if let missingTools = viewModel.minisDevMissingHostTools {
            if missingTools.isEmpty {
                Text(AppLocalized("Required device-side build tools were found during deployment. No deb packages were installed."))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(String(format: AppLocalized("Environment deployed, but these device-side dependencies are missing: %@. V1 may need the listed host tools; v2 bundles its Alpine compiler runtime but still needs native link/sign tools. root-mode/sudo is only needed if Run Device Commands as Root is enabled. The archive’s optional debs were not installed."),
                            missingTools.joined(separator: ", ")))
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if viewModel.minisDevIsManaged {
            Text(AppLocalized("Host-tool availability was not recorded for this deployment. Replace the environment to check it; no deb packages are installed automatically."))
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Only an operation in flight locks the controls: every other
    /// prerequisite is reported by the tap itself, because a silently disabled
    /// row teaches the user nothing.
    private var minisDevControlsDisabled: Bool {
        viewModel.isProcessing || viewModel.isMinisDevOperation
    }

    private func beginMinisDevFileImport() {
        if let reason = viewModel.minisDevDeploymentUnavailableReason {
            presentMinisDevBlocker(reason)
            return
        }
        showMinisDevFileImporter = true
    }

    /// [T-minisdev-cold-launch-shortcut] Linux is mounted in this process, so
    /// MinisDev cannot be deployed until the next cold launch — but the user
    /// should not have to remember "reopen Minis and open Rootfs Management
    /// BEFORE any chat". Nothing can unmount the kernel in-process (there is no
    /// teardown; the boot flag is one-way), so the honest fix is to arm the
    /// maintenance gate here and have them force-quit: the next launch then
    /// lands on the maintenance page with the kernel still unbooted, and the
    /// archive picker is reachable from there.
    ///
    /// `requestForNextLaunch()` writes only the timestamp — no operation — so
    /// this cannot reset or deploy anything by itself.
    private var minisDevNeedsColdLaunch: Bool {
        ISHKernel.shared.isBooted || RootfsManager.shared.didResetWhileBooted
    }

    private func armMinisDevColdLaunch() {
        guard SessionActivityTracker.shared.busySessions.isEmpty,
              !BackupRunController.shared.isRunning,
              !viewModel.isProcessing else {
            MinisToast.show(AppLocalized("Stop active sessions, backups, and RootFS operations before entering maintenance mode."), duration: 3.5)
            return
        }
        RootfsMaintenanceState.shared.requestForNextLaunch()
        MinisToast.show(AppLocalized("Maintenance mode is armed. Force-quit Minis from the app switcher, then reopen it: it will land on the RootFS page, where deployment can proceed."), duration: 5)
    }

    private func beginMinisDevRemoval() {
        if let reason = viewModel.minisDevUnavailableReason {
            presentMinisDevBlocker(reason)
            return
        }
        viewModel.showMinisDevRemoveConfirmation = true
    }

    /// Answer the tap: the card keeps the reason as its one diagnostic line,
    /// and a toast makes it visible without scrolling back up to it.
    private func presentMinisDevBlocker(_ reason: String) {
        viewModel.showMinisDevError(reason)
        MinisToast.show(reason, duration: 3.5)
    }
}

/// Bounded file download delegate for the pinned MinisDev tarball. URLSession
/// streams the response to disk, and an oversized Content-Length/body is
/// cancelled immediately instead of filling all remaining device storage.
private final class MinisDevArchiveDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let progress: (Int64, Int64) -> Void
    private let completion: (URL?, URLResponse?, Error?) -> Void
    private var stagedURL: URL?
    private var validationError: Error?

    init(progress: @escaping (Int64, Int64) -> Void,
         completion: @escaping (URL?, URLResponse?, Error?) -> Void) {
        self.progress = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > MinisDevEnvironmentInstaller.archiveByteCount
            || totalBytesWritten > MinisDevEnvironmentInstaller.archiveByteCount {
            validationError = MinisDevEnvironmentInstaller.InstallError.wrongSize(totalBytesWritten)
            downloadTask.cancel()
            return
        }
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme?.lowercased() == "https" else {
            validationError = NSError(domain: "MinisDevDownload", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: AppLocalized("Refusing an HTTPS redirect to a non-HTTPS URL.")])
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: location.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            guard size == MinisDevEnvironmentInstaller.archiveByteCount else {
                validationError = MinisDevEnvironmentInstaller.InstallError.wrongSize(size)
                return
            }
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("MinisDev-download-\(UUID().uuidString).tar.gz")
            try FileManager.default.moveItem(at: location, to: destination)
            stagedURL = destination
        } catch {
            validationError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion(stagedURL, task.response, validationError ?? error)
        stagedURL = nil
    }
}

class RootfsManagementViewModel: ObservableObject {
    private static let backupPathDefaultsKey = "rootfsManagement.persistedBackupPath"
    @Published var isInstalled = false
    @Published var isProcessing = false
    @Published var statusMessage = ""
    @Published var resultMessage: String?
    @Published var lastOperationSuccess = false
    @Published var rootfsSize: Int64 = 0
    @Published var hasBackup = false
    @Published var showResetConfirmation = false
    @Published var showResetWithBackupConfirmation = false
    @Published var showMinisDevDeployConfirmation = false
    @Published var showMinisDevRemoveConfirmation = false
    @Published var minisDevDownloadURL = ""
    @Published private(set) var minisDevState: MinisDevEnvironmentInstaller.State = .absent
    @Published private(set) var minisDevArchiveName: String?
    @Published private(set) var minisDevStatusMessage = ""
    @Published private(set) var minisDevProgress: Double?
    @Published private(set) var minisDevOperationSucceeded = false
    @Published private(set) var isMinisDevOperation = false
    @Published private(set) var minisDevRootHideState: MinisDevEnvironmentInstaller.RootHideDocumentsState = .unavailable("")
    @Published private(set) var isCheckingMinisDevState = false
    /// [T-minisdev-roothide-removal] What an explicit "remove the old RootHide
    /// deployment" would delete. Built from the SAME scan as the state above,
    /// so the directory the confirmation names is the directory the removal
    /// re-verifies and deletes.
    @Published private(set) var minisDevRootHideRemovalPlan: MinisDevEnvironmentInstaller.RootHideRemovalPlan?
    @Published var showRootHideRemovalConfirmation = false
    /// [T-rootfs-maintenance-pending] The cold-launch operation the user has
    /// queued. Displayed so the button state can say "queued" instead of
    /// silently doing nothing.
    @Published private(set) var pendingMaintenanceOperation: RootfsMaintenanceOperation?
    /// The action a tap asked for, once the user confirms queuing it.
    @Published var maintenanceQueuePrompt: RootfsMaintenanceOperation?
    /// [T-rootfs-maintenance-pending] The result the automatic maintenance run
    /// produced, kept separately so the maintenance landing screen can show it
    /// after the operation has finished. Nil until one has run.
    @Published private(set) var maintenanceRunSummary: String?

    private var backupURL: URL?
    private var pendingMinisDevArchiveURL: URL?
    private var minisDevDownloadTask: URLSessionDownloadTask?
    private var minisDevDownloadSession: URLSession?
    private var minisDevDownloadDelegate: MinisDevArchiveDownloadDelegate?
    private var minisDevShellHandle: DeviceShellProcessHandle?
    private var pendingArchiveIsTemporary = false
    /// [T-minisdev-generic-archive] Set when the pending archive is a generic
    /// environment rather than the pinned kit. Nil means "pinned kit".
    private var pendingGenericArchiveFormat: MinisDevEnvironmentInstaller.EnvironmentArchiveFormat?
    private var minisDevImportCancelled = false
    private var refreshGeneration = UUID()
    /// [T-rootfs-first-entry-install] onAppear 会因导航/弹窗重复触发；每个页面实例
    /// 对一次真正的自动安装尝试只执行一次。暂时被活跃会话/维护队列挡住时不消耗
    /// 这次机会，安装失败后则保持已尝试状态，避免前后台切换形成无限重试。
    private var didAttemptAutomaticRootfsInstallation = false

    /// [R19.6 E3] RootFS bulk file work (archive import/staging, MinisDev and
    /// generic environment unpack/install/remove, reset, restore, size scan)
    /// runs on GCD global queues — never on the main thread or the Swift
    /// cooperative pool. It is background-class `fileDecode` work, so each
    /// worker closure holds the shared background lease for its whole duration
    /// via the blocking bridge (which only parks that GCD worker thread) and
    /// releases it with `defer`. This keeps RootFS unpacking from competing
    /// with foreground image/text decoding and makes the background quota
    /// real instead of advisory. Never call this from the main thread.
    private static func holdRootfsFileLease() -> HeavyResourceScheduler.Lease? {
        HeavyResourceScheduler.acquireBlocking(.fileDecode, background: true)
    }

    /// R19.5: seed the first paint from the last verified snapshot (in-memory,
    /// or the small persisted envelope on a cold launch) so entering this page
    /// shows "Deployed · <digest>" immediately instead of "Checking…" or a
    /// default "Not Deployed". The snapshot is only a paint hint: the background
    /// producer re-validates it and replaces every field when the verified
    /// answer differs. A true cache miss sets Checking and never fabricates
    /// `.installed`.
    init() {
        let installedNow = RootfsManager.shared.isInstalled
        isInstalled = installedNow
        if let cached = MinisDevEnvironmentInstaller.cachedMinisDevSnapshot() {
            applyCachedMinisDevSnapshot(cached, installed: installedNow)
        } else {
            isCheckingMinisDevState = true
        }
    }

    /// Adopt a cached snapshot for immediate display. A cached canonical
    /// `.installed` is only meaningful while a RootFS is actually installed;
    /// otherwise canonical is `.absent` while the cached hidden-copy facts stay
    /// usable. The background scan still overwrites all three fields.
    private func applyCachedMinisDevSnapshot(_ snapshot: MinisDevEnvironmentInstaller.CachedMinisDevSnapshot,
                                             installed: Bool) {
        let canonical: MinisDevEnvironmentInstaller.State = installed ? snapshot.canonicalState : .absent
        minisDevState = canonical
        minisDevRootHideState = snapshot.rootHideState
        minisDevRootHideRemovalPlan = snapshot.rootHideRemovalPlan
        hasBothMinisDevCopies = RootfsManagementViewModel.hasBothMinisDevCopies(canonical: canonical,
                                                                                 hidden: snapshot.rootHideState)
        isCheckingMinisDevState = false
    }

    /// RootFS-managed AND RootHide Documents copies both present. Shared by the
    /// cached first paint and the background revalidation so they cannot drift.
    private static func hasBothMinisDevCopies(canonical: MinisDevEnvironmentInstaller.State,
                                               hidden: MinisDevEnvironmentInstaller.RootHideDocumentsState) -> Bool {
        let rootfsManaged: Bool
        switch canonical {
        case .installed, .invalidManaged: rootfsManaged = true
        case .absent, .unmanagedConflict: rootfsManaged = false
        }
        let hasHiddenCopy: Bool
        switch hidden {
        case .installed, .legacy: hasHiddenCopy = true
        case .conflict(let path, _): hasHiddenCopy = path != nil
        case .unavailable, .absent: hasHiddenCopy = false
        }
        return rootfsManaged && hasHiddenCopy
    }

    var minisDevIsManaged: Bool {
        switch minisDevState {
        case .installed, .invalidManaged: return true
        default: return false
        }
    }

    var minisDevHasHiddenManaged: Bool {
        if case .installed = minisDevRootHideState { return true }
        return false
    }

    var minisDevHasHiddenConflict: Bool {
        if case .conflict = minisDevRootHideState { return true }
        return false
    }

    var minisDevRootHideUnavailableReason: String? {
        if case .unavailable(let reason) = minisDevRootHideState { return reason }
        return nil
    }

    var minisDevHasLegacyRootHideCopy: Bool {
        if case .legacy = minisDevRootHideState { return true }
        return false
    }

    var isBlockedByExistingRootHideCopy: Bool {
        switch minisDevRootHideState {
        case .installed, .legacy, .conflict, .unavailable: return true
        case .absent: return false
        }
    }

    var isRootHideTargetResolved: Bool {
        !isCheckingMinisDevState && {
            if case .unavailable = minisDevRootHideState { return false }
            return true
        }()
    }

    var hasAnyRootHideMinisDevCopy: Bool {
        switch minisDevRootHideState {
        case .installed, .legacy: return true
        case .conflict(let path, _): return path != nil
        case .unavailable, .absent: return false
        }
    }

    @Published private(set) var hasBothMinisDevCopies = false

    @MainActor
    var canDeployMinisDev: Bool {
        minisDevDeploymentUnavailableReason == nil
    }

    @MainActor
    var minisDevDeploymentUnavailableReason: String? {
        if isProcessing { return AppLocalized("Another RootFS operation is in progress. Wait for it to finish before importing or downloading an environment.") }
        if let reason = minisDevUnavailableReason { return reason }
        guard isInstalled else { return AppLocalized("RootFS is not installed. Install it first.") }
        if isCheckingMinisDevState { return AppLocalized("Checking RootHide Documents for an existing build environment…") }
        switch minisDevRootHideState {
        case .unavailable(let reason):
            return String(format: AppLocalized("Could not verify RootHide Documents; deployment is disabled: %@"), reason)
        case .installed, .legacy:
            // [T-minisdev-roothide-removal] The copy is still an obstacle to
            // deployment, but it is no longer a dead end: the card now offers to
            // remove it, and the message says so instead of only refusing.
            guard minisDevRootHideRemovalPlan != nil else {
                return AppLocalized("A complete MinisDev environment already exists in RootHide Documents. New deployment is blocked to avoid a duplicate.")
            }
            return AppLocalized("MinisDev already exists in RootHide Documents. Remove that copy first to deploy into this RootFS; both copies cannot be kept in sync.")
        case .conflict(_, let reason):
            guard minisDevRootHideRemovalPlan != nil else {
                return String(format: AppLocalized("RootHide Documents copy needs manual review: %@"), reason)
            }
            return String(format: AppLocalized("RootHide Documents has an unverified MinisDev directory that must be reviewed or removed before deployment: %@"), reason)
        case .absent: return nil
        }
    }

    /// [T-minisdev-roothide-removal] Whether the card can offer the explicit
    /// removal. Requires BOTH a removable state and the verified plan built
    /// from the same scan, so the message and the delete target cannot diverge.
    var canRemoveRootHideMinisDevCopy: Bool {
        minisDevRootHideRemovalPlan != nil && !isProcessing && !isMinisDevOperation
    }

    /// The confirmation body. It names the DETECTED kind rather than claiming a
    /// clean "managed" copy, and it says what is out of scope, because this is
    /// the one operation that reaches outside this app's RootFS.
    var rootHideRemovalConfirmationMessage: String {
        guard let plan = minisDevRootHideRemovalPlan else { return "" }
        switch plan.kind {
        case .managed:
            return String(format: AppLocalized("Remove the Minis-managed MinisDev environment at %@? Only that directory is deleted. The Linux copy in this RootFS and every sibling file are left untouched."),
                          plan.directory.path)
        case .legacy:
            return String(format: AppLocalized("Remove the verified legacy MinisDev environment at %@? It has no Minis marker, but its build files and toolchain match. Only that directory is deleted; the Linux copy in this RootFS and every sibling file are left untouched."),
                          plan.directory.path)
        case .unmanagedConflict:
            return String(format: AppLocalized("Remove %@? Minis did NOT verify this directory as its own: %@. Only that exact directory is deleted, so anything else you stored inside it is deleted too. Sibling files and the Linux copy in this RootFS are untouched."),
                          plan.directory.path, plan.detail)
        }
    }

    var rootHideRemovalConfirmationTitle: String {
        switch minisDevRootHideRemovalPlan?.kind {
        case .managed: return AppLocalized("Remove RootHide Documents Copy?")
        case .legacy: return AppLocalized("Remove Legacy RootHide Documents Copy?")
        default: return AppLocalized("Remove Unverified MinisDev Directory?")
        }
    }

    /// [T-rootfs-ui-minisdev-card] The ONE message the MinisDev card shows.
    ///
    /// The card used to print the same blocker twice (an orange footer line and
    /// another paragraph in the body) and then a chain of per-state grey
    /// paragraphs. Those states are mutually exclusive, so one value in
    /// priority order replaces all of them: the result or error of the last
    /// operation, the check in progress, an existing copy that must be reviewed
    /// by hand, and finally whatever blocks deployment right now. Pure
    /// presentation — no gating decision is taken here.
    struct MinisDevNotice {
        enum Tone {
            case success, warning, failure, info
            var color: Color {
                switch self {
                case .success: return .green
                case .warning: return .orange
                case .failure: return .red
                case .info: return .secondary
                }
            }
        }
        let message: String
        let tone: Tone
    }

    @MainActor
    var minisDevNotice: MinisDevNotice? {
        // An operation in flight owns that space: the progress row reports it.
        if isProcessing || isMinisDevOperation { return nil }
        if !minisDevStatusMessage.isEmpty {
            return MinisDevNotice(message: minisDevStatusMessage,
                                  tone: minisDevOperationSucceeded ? .success : .failure)
        }
        if isCheckingMinisDevState {
            return MinisDevNotice(message: AppLocalized("Checking RootHide Documents for an existing build environment…"),
                                  tone: .info)
        }
        if hasBothMinisDevCopies {
            return MinisDevNotice(message: AppLocalized("Both a RootFS-managed and RootHide Documents MinisDev environment are present. The RootHide Documents copy is read-only. No copy was changed."),
                                  tone: .warning)
        }
        if minisDevHasHiddenManaged || minisDevHasLegacyRootHideCopy {
            return MinisDevNotice(message: AppLocalized("A complete or verified legacy MinisDev environment already exists in RootHide Documents. This copy is read-only, and new deployment is blocked to avoid a duplicate."),
                                  tone: .warning)
        }
        if minisDevHasHiddenConflict {
            return MinisDevNotice(message: AppLocalized("A MinisDev-named directory exists in RootHide Documents, but it is not a complete Minis-managed environment. It will not be overwritten or removed."),
                                  tone: .warning)
        }
        if let reason = minisDevDeploymentUnavailableReason {
            return MinisDevNotice(message: reason, tone: .warning)
        }
        return nil
    }

    @MainActor
    var canRemoveMinisDev: Bool {
        minisDevUnavailableReason == nil
    }

    @MainActor
    var minisDevUnavailableReason: String? {
        guard DeviceEnvironmentInfo.current.kinds.contains(.roothide) else {
            return AppLocalized("MinisDev deployment requires the RootHide bootstrap and a detected RootHide environment.")
        }
        guard !RootfsManager.shared.didResetWhileBooted, !ISHKernel.shared.isBooted else {
            return AppLocalized("To deploy or remove this environment, relaunch Minis and open Rootfs Management before opening a chat; the Linux RootFS is already mounted in this process.")
        }
        guard SessionActivityTracker.shared.busySessions.isEmpty else {
            return AppLocalized("Stop all active sessions and terminals before changing the RootFS environment.")
        }
        return nil
    }

    var minisDevStateText: String {
        // [T-r19.4-minisdev-scan-cache] While a cold cache miss is being
        // verified off-main, the honest row is "checking", never the default
        // `.absent` placeholder and never an optimistic "deployed".
        if isCheckingMinisDevState {
            return AppLocalized("Checking RootHide Documents for an existing build environment…")
        }
        if hasBothMinisDevCopies {
            return AppLocalized("MinisDev exists in both RootFS and RootHide Documents; manual review required")
        }
        if minisDevHasHiddenConflict {
            if case .conflict(_, let reason) = minisDevRootHideState {
                return String(format: AppLocalized("RootHide Documents copy needs manual review: %@"), reason)
            }
        }
        if !minisDevIsManaged, case .installed(_, let digest) = minisDevRootHideState {
            return String(format: AppLocalized("Already deployed in RootHide Documents · %@"), digest)
        }
        if minisDevHasLegacyRootHideCopy {
            return AppLocalized("Legacy MinisDev detected in RootHide Documents (no Minis marker)")
        }
        if !minisDevIsManaged, case .conflict(_, let reason) = minisDevRootHideState {
            return String(format: AppLocalized("RootHide Documents copy needs manual review: %@"), reason)
        }
        switch minisDevState {
        case .absent: return AppLocalized("Not Deployed")
        case .installed(let digest): return String(format: AppLocalized("Deployed · %@"), digest)
        case .unmanagedConflict: return AppLocalized("Unmanaged /root/MinisDev — refusing to overwrite")
        case .invalidManaged(let reason): return String(format: AppLocalized("Managed environment needs repair: %@"), reason)
        }
    }

    var rootHideMinisDevStateText: String {
        switch minisDevRootHideState {
        case .unavailable(let reason): return String(format: AppLocalized("Could not verify RootHide Documents: %@"), reason)
        case .absent: return AppLocalized("Not present")
        case .installed(_, let digest): return String(format: AppLocalized("Managed copy · %@"), digest)
        case .legacy: return AppLocalized("Legacy copy · verified toolchain")
        case .conflict(_, let reason): return String(format: AppLocalized("Needs review: %@"), reason)
        }
    }

    var minisDevMissingHostTools: [String]? {
        MinisDevEnvironmentInstaller.missingHostTools()
    }

    var minisDevConfirmationTitle: String {
        minisDevIsManaged ? AppLocalized("Replace MinisDev Environment?") : AppLocalized("Deploy MinisDev Environment?")
    }

    var minisDevConfirmationMessage: String {
        // [T-minisdev-generic-archive] A generic archive is not the pinned kit,
        // so the confirmation must not quote its digest or promise its size.
        if let format = pendingGenericArchiveFormat {
            let free = ((try? FileManager.default.attributesOfFileSystem(
                forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
            let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
            if minisDevIsManaged {
                return String(format: AppLocalized("Replace the managed environment with this %@ archive at Linux /root/MinisDev? Available: %@. The archive is validated (no path escapes, no symlink escapes, bounded size) and the previous version is retained temporarily for rollback. This is not the pinned Minis kit, so its contents are not checksum-verified."),
                              format.rawValue.uppercased(), freeText)
            }
            return String(format: AppLocalized("Deploy this %@ archive to Linux /root/MinisDev? Available: %@. The archive is validated (no path escapes, no symlink escapes, bounded size). This is not the pinned Minis kit, so its contents are not checksum-verified."),
                          format.rawValue.uppercased(), freeText)
        }
        // The selected/downloaded source archive already occupies app tmp by
        // the time this confirmation appears. Report *additional* space from
        // here forward; preflight before copying/downloading includes that
        // archive size separately.
        let required = MinisDevEnvironmentInstaller.innerTarByteCount
            + MinisDevEnvironmentInstaller.expandedTreeBytes
            + (minisDevIsManaged ? MinisDevEnvironmentInstaller.expandedTreeBytes : 0)
            + 128 * 1024 * 1024
        let free = ((try? FileManager.default.attributesOfFileSystem(
            forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
        let requiredText = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
        let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        let digest = String(MinisDevEnvironmentInstaller.archiveSHA256.prefix(12))
        if minisDevIsManaged {
            return String(format: AppLocalized("Replace the managed environment with kit %@ at Linux /root/MinisDev? Estimated additional space: %@; available: %@. The previous managed version is retained temporarily for rollback. No .deb is installed."),
                          digest, requiredText, freeText)
        }
        return String(format: AppLocalized("Deploy kit %@ at Linux /root/MinisDev? Estimated additional space: %@; available: %@. This installs build tools only; no .deb is installed."),
                      digest, requiredText, freeText)
    }

    var rootfsPath: String {
        RootfsManager.shared.rootfsPath.path
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: rootfsSize, countStyle: .file)
    }

    /// 首屏原先只 refresh，缺失 RootFS 时仍要用户手动点安装。先完成廉价状态读取，
    /// 再复用手动安装入口；自动路径不得弹出维护排队确认、覆盖已有维护任务或绕过挂载保护。
    @MainActor
    func automaticallyInstallRootfsOnFirstAppearance() {
        guard !didAttemptAutomaticRootfsInstallation,
              !isInstalled, !RootfsManager.shared.isInstalled,
              !isProcessing, !isMinisDevOperation,
              pendingMaintenanceOperation == nil,
              RootfsMaintenanceState.shared.pendingOperation() == nil,
              maintenanceQueuePrompt == nil, maintenanceRunSummary == nil,
              !requiresMaintenanceForRootfsActions,
              SessionActivityTracker.shared.busySessions.isEmpty,
              !BackupRunController.shared.isRunning else { return }
        didAttemptAutomaticRootfsInstallation = true
        // 即使已进入维护模式，也必须确认内核未挂载；排队的 reset/restore/install
        // 由 refresh 的既有一次性流程优先执行，本方法不会在其完成后再补一次安装。
        // install() 原有的进度与红色错误结果继续使用，失败后仍可手动重试。
        beginRootfsAction(.install)
    }

    func refresh(force: Bool = false) {
        let generation = UUID()
        refreshGeneration = generation
        restorePersistedBackupIfAvailable()
        pendingMaintenanceOperation = RootfsMaintenanceState.shared.pendingOperation()

        // [T-rootfs-maintenance-pending] A cold maintenance launch that was
        // asked to do something does it here, so the page the user lands on is
        // also the page that reports it. `runPendingMaintenanceOperationIfAny`
        // takes (not reads) the operation, which is what makes it one-shot.
        if pendingMaintenanceOperation != nil, !isProcessing,
           RootfsMaintenanceState.shared.isActive {
            Task { @MainActor [weak self] in
                self?.runPendingMaintenanceOperationIfAny()
            }
        }

        // [T-rootfs-management-first-paint] Opening this page must not wait for
        // a filesystem scan. `isInstalled` is a cheap stat + tag read, so it is
        // safe to answer now; the MinisDev state (which walks the RootHide
        // jbroot parents and SHA-checks a 115 MB toolchain) is only scanned on
        // a cold cache or an explicit refresh.
        //
        // Before this change every `onAppear` AND every
        // `willEnterForeground` re-ran the full scan, and the RootHide
        // discovery was the part that showed up in device logs as a repeating
        // `RootHide Documents unresolved:` line.
        // [T-rootfs-installed-first-paint] Answer the ONE cheap question — "is a
        // RootFS installed?" — before the scan, not after it.
        //
        // `isInstalled` is a `fileExists` on `<rootfs>/data` plus a read of the
        // 8-byte `.arch` tag (`RootfsManager.swift:315-320`); on the device the
        // page's "已安装" row still appeared only after the WHOLE background
        // block below had finished, because that block assigned it last. The
        // slow part is not `isInstalled`: it is the RootHide Documents scan
        // behind `cachedRootHideStateAndPlan()` (walks the jbroot parents and
        // SHA-checks the 115 MB toolchain) and `getRootfsSize()` (walks the
        // tree). The user perceived all of that as "waiting for 已安装".
        //
        // So: publish `isInstalled` synchronously here (stat + tag read, sub-ms
        // on the main thread — the same cost the previous code paid on the
        // utility queue), and let the expensive fields land later in the same
        // generation-guarded block as before.
        let installedNow = RootfsManager.shared.isInstalled
        isInstalled = installedNow

        // [T-r19.5-minisdev-cached-first-paint] Adopt the last verified snapshot
        // synchronously — memory when warm, the small persisted envelope on a
        // cold launch — so the card paints "Deployed · <digest>" immediately
        // and only a true miss paints "Checking…". The background producer
        // below still re-validates the fingerprint (and rescans when it
        // changed) and replaces these published fields when the answer differs.
        if let cached = MinisDevEnvironmentInstaller.cachedMinisDevSnapshot() {
            applyCachedMinisDevSnapshot(cached, installed: installedNow)
        } else {
            isCheckingMinisDevState = true
            // Show whatever the last successful scan put in the published
            // slots (possibly empty) and mark the check in flight, so the card
            // renders immediately with a spinner instead of a blank block.
        }

        DispatchQueue.global(qos: .utility).async {
            // [R19.6 E3] RootFS state/size scan = background fileDecode work.
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            // Re-read on the slow queue: a reset/install can complete between
            // the main-thread read and this point, and the values below must
            // agree with each other.
            let installed = RootfsManager.shared.isInstalled
            let canonicalState = installed ? MinisDevEnvironmentInstaller.state() : .absent
            // `force` (an explicit pull-to-refresh or a completed operation)
            // re-derives; otherwise the cached scan is reused, which is what
            // keeps re-entering the page from re-walking the jbroot parents.
            MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScanIfNeeded(force: force)
            // [T-minisdev-scan-producer] This used to call only
            // `cachedMinisDevSnapshot()`, which READS the cache and never fills
            // it, and nothing else in the app ever called
            // `cachedRootHideStateAndPlan()`. The slot therefore stayed nil for
            // the life of the process, the `??` fallback below turned that into
            // `.unavailable("")`, and the card showed "Could not verify RootHide
            // Documents" with an EMPTY reason forever — blocking every import
            // and download even after a reinstall (the cache is per process, so
            // a fresh install simply started empty again). The device screenshot
            // of the fourth pass is exactly that empty-suffix message.
            //
            // `cachedRootHideStateAndPlan()` is the one function that scans and
            // then fills the slot (and reuses it when it is already filled), so
            // it is what this call site must use: the first paint stays cheap
            // because the main-thread path above still only READS the cache.
            let hidden = MinisDevEnvironmentInstaller.cachedRootHideStateAndPlan()
            let rootfsSize = installed ? (try? RootfsManager.shared.getRootfsSize()) : nil
            let hasBothCopies = RootfsManagementViewModel.hasBothMinisDevCopies(canonical: canonicalState,
                                                                                 hidden: hidden.state)

            DispatchQueue.main.async {
                guard self.refreshGeneration == generation else { return }
                self.isInstalled = installed
                self.minisDevState = canonicalState
                self.minisDevRootHideState = hidden.state
                self.minisDevRootHideRemovalPlan = hidden.plan
                self.hasBothMinisDevCopies = hasBothCopies
                if let rootfsSize { self.rootfsSize = rootfsSize }
                self.isCheckingMinisDevState = false
            }
        }
    }

    /// Local import accepts the outer environment ZIP or the inner gzip payload.
    /// File coordination stays around the provider read; ZIP member extraction
    /// is staged on disk before the installer validates the pinned digest.
    @MainActor
    func importMinisDevArchive(from url: URL) {
        if let reason = minisDevDeploymentUnavailableReason {
            showMinisDevError(reason)
            return
        }
        // [T-minisdev-generic-archive] The format is decided by the bytes, not
        // the extension, so a `.zip` that is really a `.tar.gz` still works and
        // an actual RAR is refused with the honest reason.
        let format = MinisDevEnvironmentInstaller.detectEnvironmentArchiveFormat(url)
        if format == .rar || !format.isSupported {
            let route = Self.importRoute(for: url, format: format)
            if case .refused(let reason) = route { showMinisDevError(reason) }
            return
        }
        // Standard files are read directly into the final staged gzip. Mounted
        // paths need an extra coordinated snapshot before ZIP extraction.
        let selectedSourceSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value
            ?? MinisDevEnvironmentInstaller.archiveByteCount
        if !hasSpaceForArchiveAndDeployment(sourceCopies: 2, sourceBytes: selectedSourceSize,
                                            outerZIP: format == .zip) {
            showMinisDevError(minisDevSpaceErrorText(sourceCopies: 2, sourceBytes: selectedSourceSize,
                                                     outerZIP: format == .zip))
            return
        }
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevImportCancelled = false
        minisDevStatusMessage = AppLocalized("Copying selected archive from Files…")
        let suffix = url.pathExtension.lowercased()
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Coordinated archive copy + ZIP/gzip staging.
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            // Keep the ORIGINAL suffix: a generic archive must reach the
            // generic installer with its bytes intact rather than being
            // normalised into a `.tar.gz` it is not.
            let local = FileManager.default.temporaryDirectory
                .appendingPathComponent("MinisDev-import-\(UUID().uuidString).\(suffix.isEmpty ? "bin" : suffix)")
            let sourceStage = FileManager.default.temporaryDirectory
                .appendingPathComponent("MinisDev-source-\(UUID().uuidString).\(suffix.isEmpty ? "bin" : suffix)")
            do {
                defer { try? FileManager.default.removeItem(at: sourceStage) }
                if MountedFolderCoordinator.isUnderMount(url) {
                    try Self.copyPickedArchive(from: url, to: sourceStage)
                } else {
                    var coordinatorError: NSError?
                    var copyError: Error?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges],
                                                   writingItemAt: sourceStage, options: .forReplacing,
                                                   error: &coordinatorError) { coordinatedSource, coordinatedDestination in
                        do {
                            try FileManager.default.copyItem(at: coordinatedSource, to: coordinatedDestination)
                        } catch { copyError = error }
                    }
                    if let coordinatorError { throw coordinatorError }
                    if let copyError { throw copyError }
                }
                let route = Self.importRoute(for: sourceStage, format: format)
                try Self.stageImportedArchive(route: route, from: sourceStage, to: local)
                DispatchQueue.main.async {
                    if self.minisDevImportCancelled {
                        self.minisDevImportCancelled = false
                        self.isProcessing = false
                        self.isMinisDevOperation = false
                        try? FileManager.default.removeItem(at: local)
                        self.showMinisDevError(AppLocalized("Import cancelled."))
                        return
                    }
                    self.isProcessing = false
                    self.isMinisDevOperation = false
                    switch route {
                    case .pinnedKit:
                        self.beginMinisDevDeployment(localArchive: local, ownsArchive: true)
                    case .generic(let genericFormat):
                        self.beginGenericEnvironmentDeployment(localArchive: local,
                                                                format: genericFormat,
                                                                ownsArchive: true)
                    case .refused:
                        try? FileManager.default.removeItem(at: local)
                    }
                }
            } catch {
                try? FileManager.default.removeItem(at: local)
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.isMinisDevOperation = false
                    self.minisDevImportCancelled = false
                    self.showMinisDevError(error.localizedDescription)
                }
            }
        }
    }

    /// Which installer a picked archive goes to.
    ///
    /// The pinned kit keeps its exact contract (size + SHA-256). Everything else
    /// is a generic environment and must pass the structural checks instead. The
    /// decision is made ONCE, from the bytes, so the copy step and the deploy
    /// step cannot disagree about what the file is.
    enum ImportRoute: Equatable {
        case pinnedKit
        case generic(MinisDevEnvironmentInstaller.EnvironmentArchiveFormat)
        case refused(String)
    }

    static func importRoute(for url: URL,
                            format: MinisDevEnvironmentInstaller.EnvironmentArchiveFormat) -> ImportRoute {
        if format == .rar {
            return .refused(AppLocalized("RAR archives are not supported. Extract the environment and re-export it as a ZIP or a .tar.gz, then choose that file."))
        }
        guard format.isSupported else {
            return .refused(AppLocalized("This file is not a recognised environment archive. Supported formats are ZIP, TAR, TAR.GZ/.TGZ and TAR.XZ."))
        }
        if format == .gzip {
            guard let digest = RootfsManager.sourceDigest(url) else {
                return .refused(AppLocalized("Could not verify the selected archive digest."))
            }
            if digest == MinisDevEnvironmentInstaller.archiveSHA256 { return .pinnedKit }
            if digest == MinisDevEnvironmentInstaller.flatV3ArchiveSHA256 { return .generic(.gzip) }
            return .refused(AppLocalized("This gzip archive is not an approved MinisDev build archive."))
        } else if format == .zip {
            guard let payload = MinisDevEnvironmentInstaller.uniqueKitGzipPayload(from: url) else {
                return .refused(AppLocalized("ZIP must contain exactly one safe MinisDevOfflineKit.tar.gz file."))
            }
            defer { try? FileManager.default.removeItem(at: payload) }
            guard let digest = RootfsManager.sourceDigest(payload) else {
                return .refused(AppLocalized("Could not verify the ZIP payload digest."))
            }
            if digest == MinisDevEnvironmentInstaller.archiveSHA256 { return .pinnedKit }
            if digest == MinisDevEnvironmentInstaller.flatV3ArchiveSHA256 { return .generic(.gzip) }
            return .refused(AppLocalized("The ZIP payload digest is not approved."))
        }
        return .refused(AppLocalized("This archive format has no approved MinisDev installer route."))
    }

    /// Stage the picked file exactly as the receiving installer expects it.
    private static func stageImportedArchive(route: ImportRoute,
                                             from source: URL,
                                             to destination: URL) throws {
        switch route {
        case .pinnedKit:
            _ = try RootfsManager.prepareMinisDevImportedArchive(from: source, to: destination)
        case .generic(.gzip):
            if MinisDevEnvironmentInstaller.detectEnvironmentArchiveFormat(source) == .zip {
                guard let payload = MinisDevEnvironmentInstaller.uniqueKitGzipPayload(from: source) else {
                    throw MinisDevEnvironmentInstaller.InstallError.invalidPayload(AppLocalized("ZIP must contain exactly one safe MinisDevOfflineKit.tar.gz file."))
                }
                try FileManager.default.moveItem(at: payload, to: destination)
            } else {
                try FileManager.default.copyItem(at: source, to: destination)
            }
        case .generic:
            throw MinisDevEnvironmentInstaller.InstallError.unsupportedEnvironmentArchive(
                AppLocalized("Only the approved legacy and flat v3 MinisDev archives can be deployed."))
        case .refused(let reason):
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload(reason)
        }
    }

    /// Files/iCloud/third-party providers require coordinated reads so a cloud
    /// placeholder is materialized and the provider gets a consistent read
    /// window. Minis-mounted folders have an additional download/read wrapper.
    private static func copyPickedArchive(from source: URL, to destination: URL) throws {
        if MountedFolderCoordinator.isUnderMount(source) {
            try MountedFolderCoordinator.copy(from: source, to: destination)
            return
        }
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [.withoutChanges],
                                       writingItemAt: destination, options: .forReplacing,
                                       error: &coordinatorError) { coordinatedSource, coordinatedDestination in
            do {
                try FileManager.default.copyItem(at: coordinatedSource, to: coordinatedDestination)
            } catch {
                copyError = error
            }
        }
        if let coordinatorError { throw coordinatorError }
        if let copyError { throw copyError }
    }

    /// [T-minisdev-generic-archive] Start a generic environment deploy.
    ///
    /// Reaching here means the file's BYTES said zip/tar/tar.gz/tar.xz, so the
    /// only remaining questions are structural, and the installer answers them
    /// by validating the staged tree before swapping anything into place.
    @MainActor
    private func beginGenericEnvironmentDeployment(localArchive: URL,
                                                   format: MinisDevEnvironmentInstaller.EnvironmentArchiveFormat,
                                                   ownsArchive: Bool) {
        guard !isProcessing else {
            if ownsArchive { try? FileManager.default.removeItem(at: localArchive) }
            return
        }
        minisDevArchiveName = localArchive.lastPathComponent
        pendingMinisDevArchiveURL = localArchive
        pendingArchiveIsTemporary = ownsArchive
        pendingGenericArchiveFormat = format
        minisDevState = MinisDevEnvironmentInstaller.state()
        if isBlockedByExistingRootHideCopy {
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("A RootHide Documents MinisDev copy or conflict is present. Review or remove it explicitly before deployment."))
            return
        }
        guard isRootHideTargetResolved else {
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("The active RootHide Documents path could not be verified. Deployment is blocked to avoid a duplicate."))
            return
        }
        switch minisDevState {
        case .installed, .invalidManaged:
            showMinisDevDeployConfirmation = true
        case .unmanagedConflict:
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("An unmanaged /root/MinisDev folder already exists. It was not changed."))
        case .absent:
            showMinisDevDeployConfirmation = true
        }
    }

    @MainActor
    private func confirmGenericEnvironmentDeployment(archive: URL,
                                                     format: MinisDevEnvironmentInstaller.EnvironmentArchiveFormat) {
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevProgress = nil
        minisDevStatusMessage = AppLocalized("Validating the environment archive…")
        let replace = minisDevIsManaged
        let shellHandle = DeviceShellProcessHandle()
        minisDevShellHandle = shellHandle
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Generic environment unpack/install (batch tar work).
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            // This deploy owns `archive` from here on.
            defer { try? FileManager.default.removeItem(at: archive) }
            do {
                _ = try RootfsManager.installGenericMinisDevEnvironment(
                    from: archive,
                    replacingManaged: replace,
                    handle: shellHandle) { phase in
                        DispatchQueue.main.async { self.minisDevStatusMessage = phase }
                    }
                let receiptIsManaged: Bool
                if case .installed = MinisDevEnvironmentInstaller.state() { receiptIsManaged = true }
                else { receiptIsManaged = false }
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: receiptIsManaged,
                                                 message: receiptIsManaged
                                                    ? AppLocalized("Environment deployed to Linux /root/MinisDev.")
                                                    : AppLocalized("Deployment finished, but its receipt did not verify as managed; review the RootFS state before use."),
                                                 forceRefresh: true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: false,
                                                 message: error.localizedDescription,
                                                 forceRefresh: true)
                }
            }
        }
    }

    /// Download a direct HTTPS link to the inner `.tar.gz` archive. Do not put
    /// a GitHub PAT in this field; a public direct release URL or an authorized
    /// short-lived HTTPS URL is required. The pinned digest below is still the
    /// authority, not the host or its `.sha256` sidecar.
    @MainActor
    func downloadMinisDevFromURL() {
        if let reason = minisDevDeploymentUnavailableReason {
            showMinisDevError(reason)
            return
        }
        guard hasSpaceForArchiveAndDeployment(sourceCopies: 1,
                                              sourceBytes: MinisDevEnvironmentInstaller.archiveByteCount,
                                              outerZIP: false) else {
            showMinisDevError(minisDevSpaceErrorText(sourceCopies: 1,
                                                     sourceBytes: MinisDevEnvironmentInstaller.archiveByteCount,
                                                     outerZIP: false))
            return
        }
        let raw = minisDevDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else {
            showMinisDevError(AppLocalized("Enter a direct HTTPS link to MinisDevOfflineKit.tar.gz."))
            return
        }
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevProgress = 0
        minisDevStatusMessage = AppLocalized("Downloading verified build environment…")

        // [R19.6 E3] The delegate-driven URLSession download runs in the system
        // daemon, so the shared `.network` background lease must span the whole
        // task. Acquire it from an async task (never blocking main), then build
        // and resume the session; release it exactly once from the completion
        // closure (captured by value, so a deallocated view model cannot leak
        // the slot). Cancellation while waiting for the slot is honoured.
        Task { @MainActor [weak self] in
            guard let lease = await HeavyResourceScheduler.shared.acquire(.network, background: true) else {
                guard let self else { return }
                self.isProcessing = false
                self.isMinisDevOperation = false
                self.showMinisDevError(AppLocalized("MinisDev download cancelled."))
                return
            }
            guard let self else {
                await HeavyResourceScheduler.shared.release(lease)
                return
            }
            guard self.isProcessing, self.isMinisDevOperation, !self.minisDevImportCancelled else {
                // Cancelled while waiting for a network slot (the cancel path
                // saw no task yet): hand the lease back and report it.
                self.minisDevImportCancelled = false
                await HeavyResourceScheduler.shared.release(lease)
                self.isProcessing = false
                self.isMinisDevOperation = false
                self.showMinisDevError(AppLocalized("MinisDev download cancelled."))
                return
            }
            // URLSession writes to a temporary file; this delegate cancels as soon
            // as the response exceeds the pinned size, preventing an arbitrary URL
            // from filling the app container before the final SHA check.
            let delegate = MinisDevArchiveDownloadDelegate { [weak self] written, expected in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.minisDevProgress = expected > 0 ? min(1, Double(written) / Double(expected)) : nil
                }
            } completion: { [weak self] location, response, error in
                Task { await HeavyResourceScheduler.shared.release(lease) }
                guard let self else {
                    if let location { try? FileManager.default.removeItem(at: location) }
                    return
                }
                DispatchQueue.main.async {
                    self.minisDevDownloadTask = nil
                    self.minisDevDownloadSession?.invalidateAndCancel()
                    self.minisDevDownloadSession = nil
                    self.minisDevDownloadDelegate = nil
                    self.minisDevProgress = nil
                    guard error == nil,
                          let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          http.url?.scheme?.lowercased() == "https",
                          let location else {
                        if let location { try? FileManager.default.removeItem(at: location) }
                        self.isProcessing = false
                        self.isMinisDevOperation = false
                        if let urlError = error as? URLError, urlError.code == .cancelled {
                            self.showMinisDevError(AppLocalized("MinisDev download cancelled."))
                        } else {
                            self.showMinisDevError(error?.localizedDescription
                                ?? AppLocalized("The HTTPS download did not return a successful archive response."))
                        }
                        return
                    }
                    self.isProcessing = false
                    self.isMinisDevOperation = false
                    self.beginMinisDevDeployment(localArchive: location, ownsArchive: true)
                }
            }
            self.minisDevDownloadDelegate = delegate
            let delegateQueue = OperationQueue()
            delegateQueue.name = "com.openminis.minisdev-download"
            delegateQueue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
            self.minisDevDownloadSession = session
            let task = session.downloadTask(with: url)
            self.minisDevDownloadTask = task
            task.resume()
        }
    }

    @MainActor
    private func beginMinisDevDeployment(localArchive: URL, ownsArchive: Bool) {
        guard !isProcessing else {
            if ownsArchive { try? FileManager.default.removeItem(at: localArchive) }
            return
        }
        minisDevArchiveName = localArchive.lastPathComponent
        pendingMinisDevArchiveURL = localArchive
        pendingArchiveIsTemporary = ownsArchive
        minisDevState = MinisDevEnvironmentInstaller.state()
        if isBlockedByExistingRootHideCopy {
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("A RootHide Documents MinisDev copy or conflict is present. Review or remove it explicitly before deployment."))
            return
        }
        guard isRootHideTargetResolved else {
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("The active RootHide Documents path could not be verified. Deployment is blocked to avoid a duplicate."))
            return
        }
        switch minisDevState {
        case .installed, .invalidManaged:
            showMinisDevDeployConfirmation = true
        case .unmanagedConflict:
            discardPendingMinisDevArchive()
            showMinisDevError(AppLocalized("An unmanaged /root/MinisDev folder already exists. It was not changed."))
        case .absent:
            if minisDevHasHiddenManaged {
                showMinisDevError(AppLocalized("A complete MinisDev environment is already installed in RootHide Documents. Remove it there first or keep using that environment; no duplicate deployment was started."))
            } else { showMinisDevDeployConfirmation = true }
        }
    }

    @MainActor
    func confirmMinisDevReplacement() {
        guard let archive = pendingMinisDevArchiveURL else { return }
        guard canDeployMinisDev else {
            showMinisDevError(AppLocalized("Stop active sessions and relaunch the app after a RootFS reset before changing the environment."))
            discardPendingMinisDevArchive()
            return
        }
        // [T-minisdev-generic-archive] Route by what the archive IS, not by
        // which button was pressed. The generic path has its own validation and
        // its own marker, so the two can never be confused downstream.
        if let format = pendingGenericArchiveFormat {
            pendingArchiveIsTemporary = false
            discardPendingArchiveKeepingURL()
            confirmGenericEnvironmentDeployment(archive: archive, format: format)
            return
        }
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevProgress = nil
        minisDevStatusMessage = AppLocalized("Verifying archive…")
        let replace = minisDevIsManaged
        let ownsArchive = pendingArchiveIsTemporary
        let shellHandle = DeviceShellProcessHandle()
        minisDevShellHandle = shellHandle
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Pinned MinisDev unpack/install (batch tar work).
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            defer { if ownsArchive { try? FileManager.default.removeItem(at: archive) } }
            do {
                try MinisDevEnvironmentInstaller.install(from: archive, replacingManaged: replace,
                    handle: shellHandle) { phase in
                    DispatchQueue.main.async { self.minisDevStatusMessage = phase }
                }
                let receiptIsManaged: Bool
                if case .installed = MinisDevEnvironmentInstaller.state() { receiptIsManaged = true }
                else { receiptIsManaged = false }
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: receiptIsManaged,
                        message: receiptIsManaged
                            ? AppLocalized("MinisDev was deployed to Linux /root/MinisDev.")
                            : AppLocalized("Deployment finished, but its receipt did not verify as managed; review the RootFS state before use."),
                        forceRefresh: true)
                }
            } catch MinisDevEnvironmentInstaller.InstallError.currentAlreadyInstalled {
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: true,
                        message: AppLocalized("This exact MinisDev environment is already deployed."))
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: false, message: error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    func removeMinisDevEnvironment() {
        guard !isProcessing, canRemoveMinisDev else {
            showMinisDevError(AppLocalized("Stop active sessions and terminals before removing the environment."))
            return
        }
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevStatusMessage = AppLocalized("Removing managed environment…")
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Bulk removal of the deployed environment tree.
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            do {
                try MinisDevEnvironmentInstaller.remove()
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: true, message: AppLocalized("MinisDev environment removed."))
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: false, message: error.localizedDescription)
                }
            }
        }
    }

    /// [T-minisdev-roothide-removal] Remove the verified legacy RootHide copy.
    ///
    /// The plan is re-validated inside the manager against a fresh scan, so a
    /// hidden root that moved between the confirmation and this call fails the
    /// removal instead of deleting the wrong tree. On success the scan cache is
    /// invalidated and the card re-renders as `.absent`, which is what finally
    /// unblocks deployment.
    func removeRootHideMinisDevCopy() {
        guard let plan = minisDevRootHideRemovalPlan else {
            showMinisDevError(AppLocalized("The RootHide Documents copy is no longer available for removal."))
            return
        }
        guard !isProcessing, !isMinisDevOperation else { return }
        isProcessing = true
        isMinisDevOperation = true
        minisDevOperationSucceeded = false
        minisDevStatusMessage = AppLocalized("Removing the RootHide Documents copy…")
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Bulk removal of the legacy RootHide copy.
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            do {
                try MinisDevEnvironmentInstaller.removeRootHideMinisDev(plan)
                DispatchQueue.main.async {
                    // Force: the state MUST re-scan, because the whole point of
                    // the operation was to change what it reports.
                    self.finishMinisDevOperation(success: true,
                                                 message: AppLocalized("Legacy RootHide Documents environment removed."),
                                                 forceRefresh: true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.finishMinisDevOperation(success: false,
                                                 message: error.localizedDescription,
                                                 forceRefresh: true)
                }
            }
        }
    }

    func cancelMinisDevOperation() {
        if let minisDevDownloadTask {
            minisDevDownloadTask.cancel()
        } else if let minisDevShellHandle {
            minisDevShellHandle.cancel()
        } else {
            // FileProvider-coordinated copy cannot be interrupted safely in the
            // middle; mark it and discard its destination as soon as it returns.
            minisDevImportCancelled = true
        }
        minisDevStatusMessage = AppLocalized("Cancelling…")
    }

    func discardPendingMinisDevArchive() {
        guard pendingMinisDevArchiveURL != nil || pendingGenericArchiveFormat != nil else { return }
        if let url = pendingMinisDevArchiveURL, pendingArchiveIsTemporary {
            try? FileManager.default.removeItem(at: url)
        }
        pendingMinisDevArchiveURL = nil
        pendingArchiveIsTemporary = false
        pendingGenericArchiveFormat = nil
        minisDevArchiveName = nil
    }

    /// Clear the pending-archive bookkeeping WITHOUT deleting the file.
    ///
    /// The deployment that is about to start owns the file's lifetime from here
    /// (it removes it in its own `defer`), so dropping the reference must not
    /// also remove it.
    private func discardPendingArchiveKeepingURL() {
        pendingMinisDevArchiveURL = nil
        pendingArchiveIsTemporary = false
        pendingGenericArchiveFormat = nil
    }

    func discardPendingMinisDevArchiveIfIdle() {
        guard !isProcessing else { return }
        discardPendingMinisDevArchive()
    }

    func showMinisDevError(_ message: String) {
        minisDevOperationSucceeded = false
        minisDevStatusMessage = message
    }

    private func finishMinisDevOperation(success: Bool, message: String, forceRefresh: Bool = false) {
        isProcessing = false
        isMinisDevOperation = false
        minisDevShellHandle = nil
        minisDevDownloadTask = nil
        minisDevProgress = nil
        minisDevOperationSucceeded = success
        minisDevStatusMessage = message
        discardPendingMinisDevArchive()
        // Keep prompt consumers from retaining a stale environment receipt on
        // both success and failure (a failed transaction may have rolled back).
        MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot()
        // [T-minisdev-roothide-removal] A completed deploy/remove changed what
        // the scan reports, so it must not be answered from the cache.
        if forceRefresh { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }
        refresh(force: forceRefresh)
    }

    private var availableMinisDevSpace: Int64 {
        ((try? FileManager.default.attributesOfFileSystem(
            forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
    }

    private func requiredMinisDevSourceSpace(sourceCopies: Int, sourceBytes: Int64,
                                             outerZIP: Bool) -> Int64 {
        // Import stages a source snapshot and a normalized payload. A ZIP can
        // transiently hold sourceStage + one extracted gzip candidate (capped
        // at 512 MiB); that candidate is MOVED into the deploy path, not copied.
        // A direct gzip needs sourceStage + destination, both sized by source.
        let importCopies: Int64
        if outerZIP {
            importCopies = sourceBytes + 512 * 1024 * 1024
        } else {
            importCopies = Int64(max(0, sourceCopies)) * sourceBytes
        }
        return importCopies
            + MinisDevEnvironmentInstaller.legacyWrapperExpandedBytes
            + MinisDevEnvironmentInstaller.innerTarByteCount
            + MinisDevEnvironmentInstaller.expandedTreeBytes
            + (minisDevIsManaged ? MinisDevEnvironmentInstaller.expandedTreeBytes : 0)
            + 128 * 1024 * 1024
    }

    private func hasSpaceForArchiveAndDeployment(sourceCopies: Int, sourceBytes: Int64,
                                                  outerZIP: Bool) -> Bool {
        availableMinisDevSpace >= requiredMinisDevSourceSpace(sourceCopies: sourceCopies,
                                                              sourceBytes: sourceBytes,
                                                              outerZIP: outerZIP)
    }

    private func minisDevSpaceErrorText(sourceCopies: Int, sourceBytes: Int64,
                                        outerZIP: Bool) -> String {
        let free = ByteCountFormatter.string(fromByteCount: availableMinisDevSpace, countStyle: .file)
        let required = ByteCountFormatter.string(fromByteCount: requiredMinisDevSourceSpace(sourceCopies: sourceCopies,
                                                                                             sourceBytes: sourceBytes,
                                                                                             outerZIP: outerZIP), countStyle: .file)
        return String(format: AppLocalized("Not enough free space to stage and deploy the environment: need about %@, available %@. Free storage and try again."),
                      required, free)
    }

    func install() {
        isProcessing = true
        statusMessage = AppLocalized("Installing rootfs...")
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] RootFS install/unpack (batch tar work).
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            do {
                try RootfsManager.shared.installIfNeeded()

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    // [T-r15-no-install-banner] Success is already obvious from
                    // the page state; do not add a green "Rootfs installed
                    // successfully" row. Errors below still report.
                    self.resultMessage = nil
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ " + String(format: AppLocalized("Installation failed: %@"), error.localizedDescription)
                }
            }
        }
    }

    /// [T-rootfs-maintenance-pending] Whether the destructive RootFS actions must
    /// be deferred to a cold launch.
    ///
    /// True while this process has mounted the kernel, or after a
    /// reset-while-mounted poisoned it. In both cases the buttons stay tappable
    /// and the tap queues the operation instead of doing nothing.
    var requiresMaintenanceForRootfsActions: Bool {
        ISHKernel.shared.isBooted || RootfsManager.shared.didResetWhileBooted
    }

    /// Route one RootFS action: run it now when the kernel is not mounted,
    /// otherwise queue it for the next cold maintenance launch.
    ///
    /// This is the only entry point the three buttons use, so "what a tap does"
    /// is decided in exactly one place.
    @MainActor
    func beginRootfsAction(_ operation: RootfsMaintenanceOperation) {
        guard !isProcessing else { return }
        switch operation {
        case .restore:
            guard hasBackup else {
                resultMessage = "❌ " + AppLocalized("No backup available")
                lastOperationSuccess = false
                return
            }
        case .reset, .install:
            break
        }
        guard requiresMaintenanceForRootfsActions, !RootfsMaintenanceState.shared.isActive else {
            // No kernel mounted (or we are already in maintenance): the action
            // can run in this process, so keep the existing direct path and its
            // confirmation.
            performRootfsActionNow(operation)
            return
        }
        maintenanceQueuePrompt = operation
    }

    /// The restore row has to supply the enum's associated backup path. The
    /// action itself still flows through `beginRootfsAction`; the path is
    /// pinned again from `backupURL` when an operation is actually queued.
    @MainActor
    func beginRestoreRootfsAction() {
        beginRootfsAction(.restore(backupPath: backupURL?.path ?? ""))
    }

    /// The existing in-process paths, unchanged.
    @MainActor
    private func performRootfsActionNow(_ operation: RootfsMaintenanceOperation) {
        switch operation {
        case .reset(let keepUserData):
            if keepUserData { showResetWithBackupConfirmation = true } else { showResetConfirmation = true }
        case .install:
            install()
        case .restore:
            restoreBackup()
        }
    }

    /// Confirm and queue the operation for the next cold launch.
    @MainActor
    func queueRootfsMaintenanceOperation() {
        guard let operation = maintenanceQueuePrompt else { return }
        // [T-maintenance-queue-guards] The old "prepare maintenance restart"
        // flow carried these three checks inside its own alert. Removing that
        // button (fourth pass: nobody understood it) must not remove the checks
        // with it: queueing a reset/restore while a session, a backup or another
        // RootFS operation is still writing would run the destructive step on
        // the NEXT launch against data that changed in between. Refuse here, at
        // the single point that actually arms the gate.
        guard SessionActivityTracker.shared.busySessions.isEmpty,
              !BackupRunController.shared.isRunning,
              !isProcessing else {
            maintenanceQueuePrompt = nil
            resultMessage = "❌ " + AppLocalized("Stop active sessions, backups, and RootFS operations before entering maintenance mode.")
            lastOperationSuccess = false
            return
        }
        if case .restore = operation, let backup = backupURL {
            // Pin the exact backup so the maintenance launch restores the one
            // the user was looking at, not whatever is latest at that time.
            RootfsMaintenanceState.shared.requestOperationForNextLaunch(.restore(backupPath: backup.path))
        } else if case .restore = operation {
            maintenanceQueuePrompt = nil
            resultMessage = "❌ " + AppLocalized("No backup available")
            lastOperationSuccess = false
            return
        } else {
            RootfsMaintenanceState.shared.requestOperationForNextLaunch(operation)
        }
        pendingMaintenanceOperation = RootfsMaintenanceState.shared.pendingOperation() ?? operation
        maintenanceQueuePrompt = nil
        RootfsMaintenanceState.shared.requestForNextLaunch()
        lastOperationSuccess = true
        minisDevStatusMessage = ""
        resultMessage = "✅ " + String(format: AppLocalized("Queued for the next launch: %@. Force-quit Minis, then reopen it within 10 minutes to run it in maintenance mode."),
                                       operation.localizedTitle)
    }

    /// The one-line prompt shown in the confirmation alert body.
    func maintenanceQueuePromptMessage(for operation: RootfsMaintenanceOperation) -> String {
        String(format: AppLocalized("Linux is mounted in this process, so %@ cannot run now. Queue it for a cold maintenance launch? Minis cannot restart itself: you force-quit it from the app switcher and reopen it within 10 minutes, and the queued operation runs automatically. Nothing runs if the window expires."),
               operation.localizedTitle)
    }

    func resetRootfs(keepUserData: Bool) {
        isProcessing = true
        statusMessage = keepUserData ? AppLocalized("Backing up and resetting...") : AppLocalized("Resetting rootfs...")
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] RootFS reset (+ optional /root backup copy).
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            do {
                let backup = try RootfsManager.shared.reset(keepUserData: keepUserData)
                MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot()

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    let previousBackup = self.backupURL
                    let persistedBackup = backup.flatMap { Self.persistBackupIfPossible($0) }
                    if let persistedBackup {
                        if let previousBackup, previousBackup.standardizedFileURL != persistedBackup.standardizedFileURL {
                            Self.removeBackupDirectory(containing: previousBackup)
                        }
                        self.backupURL = persistedBackup
                        self.hasBackup = true
                    } else if let backup {
                        if let previousBackup, Self.isRealDirectory(previousBackup) {
                            // Keep the previous verified persistent backup if
                            // this attempt could only create a temporary copy.
                            Self.removeBackupDirectory(containing: backup)
                            self.backupURL = previousBackup
                            self.hasBackup = true
                        } else {
                            self.backupURL = backup
                            self.hasBackup = true
                        }
                    } else {
                        // A previous verified backup remains available if this
                        // reset had no /root to snapshot; do not orphan/delete it.
                        self.hasBackup = self.backupURL.map(Self.isRealDirectory) ?? false
                    }

                    if keepUserData, persistedBackup != nil {
                        self.resultMessage = "✅ " + AppLocalized("Rootfs reset with backup created")
                    } else if keepUserData, backup != nil, previousBackup != nil, self.backupURL == previousBackup {
                        self.lastOperationSuccess = false
                        self.resultMessage = "❌ " + AppLocalized("Could not move the new backup to persistent storage. The previous backup remains available.")
                    } else if keepUserData, backup != nil {
                        self.resultMessage = "⚠️ " + AppLocalized("Could not move the backup to persistent storage. The temporary backup may be lost when the app exits.")
                    } else if keepUserData, self.hasBackup {
                        self.resultMessage = "✅ " + AppLocalized("No /root folder existed. The previously saved backup is still available.")
                    } else if keepUserData {
                        self.resultMessage = "✅ " + AppLocalized("Rootfs reset complete. No /root folder existed, so no backup was created.")
                    } else {
                        self.resultMessage = "✅ " + AppLocalized("Rootfs reset complete. Restart app to reinstall.")
                    }

                    self.refresh()
                }
            } catch {
                MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot()
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ " + String(format: AppLocalized("Reset failed: %@"), error.localizedDescription)
                }
            }
        }
    }

    func restoreBackup() {
        guard let backupURL = backupURL else {
            resultMessage = "❌ " + AppLocalized("No backup available")
            return
        }

        isProcessing = true
        statusMessage = AppLocalized("Restoring user data...")
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] /root restore (bulk file copy).
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            do {
                let stagedRoot = backupURL
                try RootfsManager.shared.restoreUserData(from: stagedRoot)

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    self.resultMessage = "✅ " + AppLocalized("User data restored successfully")
                    self.removePersistedBackup()
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ " + String(format: AppLocalized("Restore failed: %@"), error.localizedDescription)
                }
            }
        }
    }

    private func restorePersistedBackupIfAvailable() {
        guard let path = UserDefaults.standard.string(forKey: Self.backupPathDefaultsKey) else {
            hasBackup = backupURL.map(Self.isRealDirectory) ?? false
            return
        }
        let candidate = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
        let support = appSupport.appendingPathComponent("RootfsBackups", isDirectory: true).standardizedFileURL
        let container = candidate.deletingLastPathComponent().standardizedFileURL
        guard candidate.lastPathComponent == "root",
              UUID(uuidString: container.lastPathComponent) != nil,
              container.deletingLastPathComponent().standardizedFileURL == support,
              Self.isRealDirectory(appSupport), Self.isRealDirectory(support),
              Self.isRealDirectory(container), Self.isRealDirectory(candidate) else {
            UserDefaults.standard.removeObject(forKey: Self.backupPathDefaultsKey)
            backupURL = nil
            hasBackup = false
            return
        }
        backupURL = candidate
        hasBackup = true
    }

    private static func persistBackupIfPossible(_ backupRoot: URL) -> URL? {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
        let support = appSupport.appendingPathComponent("RootfsBackups", isDirectory: true).standardizedFileURL
        let destination = support.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
            try fm.createDirectory(at: support, withIntermediateDirectories: true)
            guard Self.isRealDirectory(appSupport), Self.isRealDirectory(support),
                  Self.isRealDirectory(backupRoot), backupRoot.lastPathComponent == "root" else { return nil }
            try fm.moveItem(at: backupRoot.deletingLastPathComponent(), to: destination)
            let root = destination.appendingPathComponent("root", isDirectory: true).standardizedFileURL
            guard Self.isRealDirectory(destination), Self.isRealDirectory(root) else {
                try? fm.removeItem(at: destination)
                return nil
            }
            UserDefaults.standard.set(root.path, forKey: backupPathDefaultsKey)
            return root
        } catch {
            return nil
        }
    }

    /// [T-rootfs-maintenance-pending] Run the operation a cold maintenance launch
/// was queued for.
    ///
    /// Called once from the maintenance landing screen. The operation is taken
    /// (not read), so a second appearance of that screen in the same process
    /// cannot replay a destructive action. In this process the kernel was never
    /// booted — that is what maintenance mode guarantees — so the ordinary
    /// direct paths are safe to use here.
    @MainActor
    func runPendingMaintenanceOperationIfAny() {
        guard !isProcessing else { return }
        guard let operation = RootfsMaintenanceState.shared.takePendingOperation() else { return }
        // The published mirror exists only to render the "queued" row; the
        // operation itself is now owned by this run.
        pendingMaintenanceOperation = nil
        maintenanceRunSummary = nil
        isProcessing = true
        lastOperationSuccess = false
        resultMessage = nil
        statusMessage = operation.localizedTitle
        DispatchQueue.global(qos: .userInitiated).async {
            // [R19.6 E3] Cold-launch maintenance reset/install/restore.
            let lease = Self.holdRootfsFileLease()
            defer { HeavyResourceScheduler.releaseBlocking(lease) }
            let outcome: Result<String, Error>
            var quietInstall = false
            do {
                switch operation {
                case .reset(let keepUserData):
                    let backup = try RootfsManager.shared.reset(keepUserData: keepUserData)
                    outcome = .success(backup == nil
                        ? AppLocalized("RootFS reset complete. Install the RootFS again before using Linux.")
                        : AppLocalized("RootFS reset with a saved /root backup. Install the RootFS again before restoring it."))
                case .install:
                    try RootfsManager.shared.installIfNeeded()
                    outcome = .success(AppLocalized("Rootfs installed successfully"))
                    quietInstall = true
                case .restore(let backupPath):
                    let url = URL(fileURLWithPath: backupPath, isDirectory: true)
                    try RootfsManager.shared.restoreUserData(from: url)
                    outcome = .success(AppLocalized("User data restored successfully"))
                }
            } catch {
                outcome = .failure(error)
            }
            let suppressInstallBanner = quietInstall
            DispatchQueue.main.async {
                self.isProcessing = false
                switch outcome {
                case .success(let message):
                    self.lastOperationSuccess = true
                    // [T-r15-no-install-banner] Install success needs no green row.
                    if suppressInstallBanner {
                        self.resultMessage = nil
                    } else {
                        self.resultMessage = "✅ " + message
                    }
                    // A reset/restore invalidates every cached RootFS-derived
                    // answer, so re-establish both the install state and the
                    // MinisDev scan.
                    MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan()
                case .failure(let error):
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ " + error.localizedDescription
                }
                self.maintenanceRunSummary = self.resultMessage
                self.refresh(force: true)
            }
        }
    }

    private func removePersistedBackup() {
        if let backupURL { Self.removeBackupDirectory(containing: backupURL) }
        backupURL = nil
        hasBackup = false
        UserDefaults.standard.removeObject(forKey: Self.backupPathDefaultsKey)
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private static func removeBackupDirectory(containing root: URL) {
        guard isRealDirectory(root), root.lastPathComponent == "root" else { return }
        let parent = root.deletingLastPathComponent().standardizedFileURL
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
        let support = appSupport.appendingPathComponent("RootfsBackups", isDirectory: true).standardizedFileURL
        let isPersistentBackup = UUID(uuidString: parent.lastPathComponent) != nil
            && parent.deletingLastPathComponent().standardizedFileURL == support
            && isRealDirectory(appSupport) && isRealDirectory(support)
        let temporary = fm.temporaryDirectory.standardizedFileURL
        let isLegacyTemporaryBackup = parent.lastPathComponent.hasPrefix("rootfs-backup-")
            && parent.deletingLastPathComponent().standardizedFileURL == temporary
        if isPersistentBackup || isLegacyTemporaryBackup {
            try? FileManager.default.removeItem(at: parent)
        }
    }
}

#Preview {
    CompatNavigationStack {
        RootfsManagementView()
    }
}

// MARK: - Container Network [T-container-network-dns GH#396]

/// DNS for the Shell Container: follow the system (Auto, default) or use the
/// servers entered here (Custom). Parsing, validation and the resolv.conf
/// content live in `ContainerDnsSettings` (NetworkMonitor.swift); this view
/// only edits the two settings and applies them.
struct ContainerNetworkSection: View {
    @AppStorage(ContainerDnsSettings.modeKey) private var modeRaw = ContainerDnsSettings.Mode.auto.rawValue
    @AppStorage(ContainerDnsSettings.serversKey) private var savedServers = ""
    @State private var draft = ""
    @State private var inUse: [String] = []
    /// [T-list-onappear-once] See AOJITSettingsSection.didLoad.
    @State private var didLoad = false

    private var mode: ContainerDnsSettings.Mode { ContainerDnsSettings.Mode(rawValue: modeRaw) ?? .auto }
    private var parsed: ContainerDnsSettings.Parsed { ContainerDnsSettings.parse(draft) }
    private var draftChanged: Bool { parsed.servers != ContainerDnsSettings.parse(savedServers).servers }

    var body: some View {
        Section {
            Picker(AppLocalized("DNS Mode"), selection: Binding(get: { mode }, set: { setMode($0) })) {
                Text(AppLocalized("Auto")).tag(ContainerDnsSettings.Mode.auto)
                Text(AppLocalized("Custom")).tag(ContainerDnsSettings.Mode.custom)
            }
            if mode == .custom {
                TextField(AppLocalized("One IPv4 or IPv6 address per line"), text: $draft)
                    .lineLimit(6)
                    .font(.system(.body, design: .monospaced))
                    .compat14TextInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)
                if !parsed.invalid.isEmpty {
                    Text(String(format: AppLocalized("Not a valid IPv4 or IPv6 address: %@"), parsed.invalid.joined(separator: ", ")))
                        .font(.caption)
                        .foregroundColor(.red)
                } else if parsed.servers.isEmpty {
                    Text(AppLocalized("Enter at least one DNS server. Until then the system DNS is used."))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                Button(AppLocalized("Save DNS Servers")) { save() }
                    .disabled(!parsed.invalid.isEmpty || parsed.servers.isEmpty || !draftChanged)
            }
            if !inUse.isEmpty {
                CompatLabeledContent("In Use", value: inUse.joined(separator: "\n"))
                    .font(.system(.footnote, design: .monospaced))
            }
        } header: {
            Text(AppLocalized("Container Network"))
        } footer: {
            Text(mode == .auto
                 ? "Auto follows the system DNS and updates on every network change. Keep Auto when a proxy app runs in Fake-IP or TUN mode, or a VPN provides DNS."
                 : "Custom writes only these servers to the container's /etc/resolv.conf and keeps them when the network changes. Separate addresses with new lines or commas; Linux uses the first 3.")
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            draft = ContainerDnsSettings.parse(savedServers).servers.joined(separator: "\n")
            refreshInUse()
        }
    }

    private func setMode(_ newMode: ContainerDnsSettings.Mode) {
        modeRaw = newMode.rawValue
        apply()
    }

    private func save() {
        let result = parsed
        guard result.invalid.isEmpty, !result.servers.isEmpty else { return }
        savedServers = result.servers.joined(separator: "\n")
        draft = savedServers
        apply()
    }

    /// Rewrite the container's resolv.conf now, the same way a network change does.
    private func apply() {
        ISHKernel.shared.refreshDns()
        refreshInUse()
    }

    /// The nameservers the container is using right now, read back from the
    /// host file bind-mounted as /etc/resolv.conf.
    private func refreshInUse() {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinisChat/dns/resolv.conf")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        inUse = text.split(separator: "\n")
            .filter { $0.hasPrefix("nameserver ") }
            .map { String($0.dropFirst("nameserver ".count)) }
    }
}
