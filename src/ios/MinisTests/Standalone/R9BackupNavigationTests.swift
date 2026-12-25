#!/usr/bin/env swift
// [T-backup-destination-white-screen] R9 device-retest contract.
//
// R8 replaced the hidden programmatic push on the Backup & Restore page with a
// visible `NavigationLink` inside the destination row, next to its Toggle — and
// the destination was STILL reported as an all-white pushed page whose
// navigation bar read "Backup & Restore" (the previous page's title) with no
// form rows at all. R8 only changed the row. The push still happened inside the
// Settings sheet's path-driven `NavigationStack(path:)`, whose path is typed
// `[SettingsDestination]`; the destination detail is not a `SettingsDestination`
// and was never part of that typed path. The one destination-detail route known
// to render on the device was the add sheet's own un-bound
// `CompatNavigationStack` — a sheet, not a push on the Settings stack.
//
// R9 therefore stops pushing destination details altogether:
//   * the row body is a plain Button, a SIBLING of the Toggle, which stores the
//     tapped destination VALUE in `destinationDetail`;
//   * that value drives a `.sheet(item:)` that owns its own
//     `CompatNavigationStack` and a Done button;
//   * `BackupDestinationDetailView` is constructed only inside that sheet's
//     content closure, never while drawing the destination list;
//   * the detail paints its static rows immediately and owns ONE async scan,
//     started from the root `.compatTask(id:)` after a yield — no loader,
//     scanner or rclone sync is called from `body`; and
//   * `BackupAndRestoreView` no longer mounts the tab nobody selected, so the
//     hidden restore Form's `onAppear` / tasks cannot run on first entry, while
//     a tab that HAS been visited stays mounted and keeps its state.
//
// Source-contract only: no simulator, no compiler, no device.
//
// Run: swift R9BackupNavigationTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
/// Slice from `start` up to (not including) the next `end`, or to EOF if `end`
/// is absent.
func section(_ text: String, from start: String, to end: String) -> String {
    guard let s = text.range(of: start) else { return "" }
    if let e = text.range(of: end, range: s.upperBound..<text.endIndex) {
        return String(text[s.lowerBound..<e.lowerBound])
    }
    return String(text[s.lowerBound...])
}
func occurrenceCount(_ needle: String, in text: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    return text.components(separatedBy: needle).count - 1
}
func squashed(_ text: String) -> String {
    text.components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}
/// Drops `//` and `/* … */` comments while leaving string literals intact, so
/// the absence checks below cannot be satisfied or defeated by prose.
func strippingComments(_ text: String) -> String {
    let chars = Array(text)
    var out = ""
    var i = 0
    var inBlock = false
    var inString = false
    var escaped = false
    while i < chars.count {
        let c = chars[i]
        let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
        if inBlock {
            if c == "*", next == "/" {
                inBlock = false
                i += 2
                continue
            }
            if c == "\n" { out.append(c) }
            i += 1
            continue
        }
        if inString {
            out.append(c)
            if escaped {
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "\"" {
                inString = false
            }
            i += 1
            continue
        }
        if c == "\"" {
            inString = true
            out.append(c)
            i += 1
            continue
        }
        if c == "/", next == "/" {
            while i < chars.count, chars[i] != "\n" { i += 1 }
            continue
        }
        if c == "/", next == "*" {
            inBlock = true
            i += 2
            continue
        }
        out.append(c)
        i += 1
    }
    return out
}

var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}

// MARK: - Sources

let backup = source("Views/Settings/BackupSettingsView.swift")
let detail = source("Views/Settings/BackupDestinationDetailView.swift")
let container = source("Views/Settings/BackupAndRestoreView.swift")
let destinations = source("Agent/Backup/BackupDestinations.swift")
let restore = source("Views/Settings/BackupRestoreView.swift")

let backupCode = strippingComments(backup)
let detailCode = strippingComments(detail)
let containerCode = strippingComments(container)

check("the backup sources load",
      !backup.isEmpty && !detail.isEmpty && !container.isEmpty
      && !destinations.isEmpty && !restore.isEmpty)

// MARK: - 1. Backup destinations are presented by a truly lazy sheet

check("the destination sheet is driven by one captured-value item",
      backupCode.contains("@State private var destinationDetail: DestinationDetail?")
      && backupCode.contains("private enum DestinationDetail: Identifiable")
      && backupCode.contains("case remote(RcloneRemoteStore.Remote)")
      && backupCode.contains("case folder(MountedFolderEntry)"))

let sheetSection = section(backupCode,
                           from: ".sheet(item: $destinationDetail) { detail in",
                           to: ".sheet(isPresented: $showAddDestination) {")
check("the destination sheet modifier was found", !sheetSection.isEmpty)
check("the destination sheet is its own CompatNavigationStack (not a push on the Settings stack)",
      sheetSection.contains("CompatNavigationStack {"))
check("the remote detail view is constructed inside the sheet content only",
      occurrenceCount("BackupDestinationDetailView(target: .remote(r))", in: backupCode) == 1
      && sheetSection.contains("BackupDestinationDetailView(target: .remote(r))"))
check("the folder detail view is constructed inside the sheet content only",
      occurrenceCount("BackupDestinationDetailView(target: .folder(folder))", in: backupCode) == 1
      && sheetSection.contains("BackupDestinationDetailView(target: .folder(folder))"))
check("the sheet switches on the captured value and re-looks nothing up",
      sheetSection.contains("switch detail {")
      && sheetSection.contains("case .remote(let r):")
      && sheetSection.contains("case .folder(let folder):")
      && !sheetSection.contains("first(where:")
      && !sheetSection.contains("first {"))
check("opening the sheet refreshes the same mirrors as before",
      sheetSection.contains("remotes = RcloneRemoteStore.remotes")
      && sheetSection.contains("destinationIds = BackupDestinations.selectedIds"))
check("each detail sheet has its own Done button that clears the item",
      occurrenceCount("Button(AppLocalized(\"Done\")) { destinationDetail = nil }", in: sheetSection) == 2
      && occurrenceCount("ToolbarItem(placement: .compatTopBarTrailing)", in: sheetSection) == 2)

// Strip comments: the section's prose explains why a NavigationLink was
// removed, and that word must not trip the absence checks below.
let destinationSection = strippingComments(section(backupCode,
                                                   from: "private var destinationSection: some View {",
                                                   to: "private func destinationBinding(for folder: MountedFolderEntry) -> Binding<Bool> {"))
check("the destination section was found", !destinationSection.isEmpty)
check("destination rows no longer use a NavigationLink at all",
      !destinationSection.contains("NavigationLink"))
check("destination rows no longer construct the detail view in the row body",
      !destinationSection.contains("BackupDestinationDetailView("))
check("no eager or hidden link plumbing is used for destination rows",
      !destinationSection.contains("NavigationLink(destination:")
      && !destinationSection.contains("isActive:")
      && !destinationSection.contains("onTapGesture")
      && !destinationSection.contains("first(where:"))
check("server rows open the sheet from a feedback Button setting the captured remote",
      destinationSection.contains("destinationDetail = .remote(r)")
      && destinationSection.contains(".buttonStyle(SettingsNavigationButtonStyle())")
      && destinationSection.contains("Toggle(AppLocalized(\"\"), isOn: Binding(")
      && destinationSection.contains("RcloneRemoteStore.setEnabled(r.name, on)"))
check("folder rows open the sheet from a feedback Button setting the captured folder",
      destinationSection.contains("destinationDetail = .folder(folder)")
      && destinationSection.contains(".buttonStyle(SettingsNavigationButtonStyle())")
      && destinationSection.contains("Toggle(AppLocalized(\"\"), isOn: destinationBinding(for: folder))"))
// The section also owns the "Add Backup Destination…" row, so the shared
// style appears three times: two Toggle-sibling rows plus that add entry.
check("the row buttons fill the leading space with whole-row feedback next to the switches",
      occurrenceCount(".buttonStyle(SettingsNavigationButtonStyle())", in: destinationSection) == 3
      && backupCode.contains(".settingsNavigationResponse()")
      && occurrenceCount(".listRowInsets(EdgeInsets())", in: destinationSection) == 3
      && occurrenceCount(".padding(.trailing, 16)", in: destinationSection) == 2
      && occurrenceCount(".fixedSize()", in: destinationSection) == 2
      && occurrenceCount(".labelsHidden()", in: destinationSection) == 2)
check("row swipe-remove still works for both destination kinds",
      destinationSection.contains("RcloneRemoteStore.remove(name: r.name)")
      && destinationSection.contains("BackupDestinations.forget(folder.id)")
      && occurrenceCount(".compatSwipeActions(edge: .trailing)", in: destinationSection) >= 2
      && occurrenceCount("CompatSwipeAction(AppLocalized(\"Remove\"), systemImage: CompatSymbol.resolve(\"trash\"), role: .destructive)", in: destinationSection) >= 2)
check("the Add Backup Destination entry is still present",
      destinationSection.contains("showAddDestination = true")
      && destinationSection.contains("Text(AppLocalized(\"Add Backup Destination…\"))")
      && destinationSection.contains("Text(AppLocalized(\"Backup Destinations\"))"))
check("the Backup page still starts its off-main rclone sync on appear",
      backupCode.contains("RcloneRemoteStore.syncToRclone()"))

// MARK: - 2. Detail first frame: static rows now, one async scan later

let detailStruct = section(detailCode,
                           from: "struct BackupDestinationDetailView: View {",
                           to: "struct RcloneFolderBrowser: View {")
check("the destination detail struct was found", !detailStruct.isEmpty)

let detailBody = section(detailStruct,
                         from: "var body: some View {",
                         to: "private var scanKey: String {")
check("the detail body was found", !detailBody.isEmpty)
check("the detail body is the Form titled with the destination's own name",
      detailBody.contains("var body: some View {")
      && detailBody.contains(".navigationTitle(title)")
      && detailBody.contains(".navigationBarTitleDisplayMode(.inline)")
      && detailStruct.contains("case .remote(let r): return r.name")
      && detailStruct.contains("case .folder(let f): return f.name"))
check("the only work the detail body schedules is the single root scan task",
      detailBody.contains(".compatTask(id: scanKey) { await loadInitialPackages() }")
      && occurrenceCount("loadInitialPackages", in: detailBody) == 1
      && !detailBody.contains("await loadPackages(")
      && !detailBody.contains("await loadFolderPackages(")
      && !detailBody.contains("scanPackages(")
      && !detailBody.contains("listPackages(")
      && !detailBody.contains("syncToRclone")
      && !detailBody.contains("FileManager")
      && !detailBody.contains("contentsOfDirectory")
      && !detailBody.contains("onAppear"))

let remoteSections = section(detailStruct,
                             from: "private func remoteSections(_ r: RcloneRemoteStore.Remote) -> some View {",
                             to: "private func rename(")
let folderSections = section(detailStruct,
                             from: "private func folderSections(_ f: MountedFolderEntry) -> some View {",
                             to: "private func test(_ r: RcloneRemoteStore.Remote) async {")
check("the remote and folder section builders were found", !remoteSections.isEmpty && !folderSections.isEmpty)
check("the detail owns exactly one scan task, attached to the Form root",
      occurrenceCount(".compatTask", in: detailStruct) == 1
      && detailStruct.contains(".compatTask(id: scanKey) { await loadInitialPackages() }")
      && detailStruct.contains("private var scanKey: String {"))
check("no package scan hangs off the rebuilt row Sections any more",
      !remoteSections.contains(".compatTask")
      && !folderSections.contains(".compatTask")
      && !remoteSections.contains("loadPackages(")
      && !folderSections.contains("loadFolderPackages(")
      && !remoteSections.contains("onAppear")
      && !folderSections.contains("onAppear"))

let scanKeySection = section(detailStruct,
                             from: "private var scanKey: String {",
                             to: "private func loadInitialPackages() async {")
check("the scan id depends only on the captured target, not on scan-written state",
      scanKeySection.contains("case .remote(let r): return \"remote:\" + r.name")
      && scanKeySection.contains("case .folder(let f): return \"folder:\" + f.id.uuidString")
      && !scanKeySection.contains("packages")
      && !scanKeySection.contains("isLoading"))

check("first paint already reads as loading for both destination kinds",
      detailStruct.contains("@State private var isLoadingPackages = true")
      && detailStruct.contains("@State private var isLoadingFolderPackages = true"))
check("the loading rows and their copy are still rendered while the scan runs",
      remoteSections.contains("if isLoadingPackages {")
      && remoteSections.contains("ProgressView(); Text(AppLocalized(\"Loading…\"))")
      && folderSections.contains("if isLoadingFolderPackages && folderPackages.isEmpty {")
      && folderSections.contains("Text(AppLocalized(\"Looking for backups…\"))"))

let loadInitial = section(detailStruct,
                          from: "private func loadInitialPackages() async {",
                          to: "private func deletePackage(_ pkg: RcloneTransfer.RemotePackage) async {")
check("the async scan kickoff was found", !loadInitial.isEmpty)
if let y = loadInitial.range(of: "await Task.yield()"),
   let r = loadInitial.range(of: "await loadPackages(r)"),
   let f = loadInitial.range(of: "await loadFolderPackages(f)") {
    check("the kickoff yields to the first frame before awaiting any loader",
          y.lowerBound < r.lowerBound && y.lowerBound < f.lowerBound)
} else {
    check("the kickoff yields to the first frame before awaiting any loader", false)
}

let loadRemote = section(detailStruct,
                         from: "private func loadPackages(_ r: RcloneRemoteStore.Remote) async {",
                         to: "private func detail(for p: RcloneTransfer.RemotePackage) -> String {")
check("the remote loader was found", !loadRemote.isEmpty)
check("remote package listing awaits the off-main rclone sync and a leased off-pool listing",
      loadRemote.contains("await RcloneRemoteStore.syncToRcloneAndWait()")
      && loadRemote.contains("withLeaseOffloading(.network, background: true) {")
      && loadRemote.contains("try RcloneTransfer.listPackages(remote: r)")
      && loadRemote.contains("isLoadingPackages = true")
      && loadRemote.contains("defer { isLoadingPackages = false }"))
check("nothing in the remote loader reads a directory or runs rclone inline",
      !loadRemote.contains("FileManager")
      && !loadRemote.contains("contentsOfDirectory")
      && !loadRemote.contains("RcloneBridge.rpc"))

let loadFolder = section(detailStruct,
                         from: "private func loadFolderPackages(_ f: MountedFolderEntry) async {",
                         to: "private func deleteFolderPackage(_ pkg: BackupDestinations.FoundPackage) async {")
check("the folder loader was found", !loadFolder.isEmpty)
check("folder package listing awaits the async scan instead of reading the directory in the view",
      loadFolder.contains("await BackupDestinations.scanPackages(folderId: f.id)")
      && loadFolder.contains("folderPackages = result.packages")
      && !loadFolder.contains("FileManager")
      && !loadFolder.contains("contentsOfDirectory")
      && !loadFolder.contains("scanPackages(in:")
      && loadFolder.contains("isLoadingFolderPackages = true")
      && loadFolder.contains("defer { isLoadingFolderPackages = false }"))
check("the folder scan the detail awaits is itself async and enumerates off the main actor",
      destinations.contains("static func scanPackages(folderId: UUID) async -> PackageScanResult")
      && destinations.contains("await manager.ensureActiveForScan(id: folderId)")
      && destinations.contains("await Task.detached(priority: .userInitiated) {")
      && destinations.contains("Self.scanPackages(in: root, folderName: folderName)"))

// MARK: - 3. Root container: a hidden tab starts no work, a visited tab keeps state

let containerBody = section(containerCode,
                            from: "var body: some View {",
                            to: "struct BackupFolderPicker: UIViewControllerRepresentable {")
check("the Backup & Restore body was found", !containerBody.isEmpty)
check("the root keeps an activation record for tabs, seeded with the initial tab",
      containerCode.contains("@State private var activatedTabs: Set<Tab>")
      && containerCode.contains("_activatedTabs = State(initialValue: Set([initialTab]))"))

let squashedRoot = squashed(containerBody)
check("the Backup form is created only behind the activated-tabs check",
      squashedRoot.contains("if activatedTabs.contains(.backup) { BackupSettingsView(embedded: true) .opacity(tab == .backup ? 1 : 0) .allowsHitTesting(tab == .backup) .accessibilityHidden(tab != .backup) }")
      && occurrenceCount("BackupSettingsView(embedded: true)", in: containerBody) == 1)
check("the Restore form is created only behind the activated-tabs check",
      squashedRoot.contains("if activatedTabs.contains(.restore) { BackupRestoreView(initialPackageURL: initialPackageURL, embedded: true) .opacity(tab == .restore ? 1 : 0) .allowsHitTesting(tab == .restore) .accessibilityHidden(tab != .restore) }")
      && occurrenceCount("BackupRestoreView(initialPackageURL: initialPackageURL, embedded: true)", in: containerBody) == 1)
check("neither tab is mounted outside its activation check",
      occurrenceCount("if activatedTabs.contains(", in: squashedRoot) == 2)

let tabSelectionSection = section(containerCode,
                                  from: "private var tabSelection: Binding<Tab> {",
                                  to: "var body: some View {")
check("the picker drives a binding that activates the chosen tab",
      containerCode.contains("Picker(AppLocalized(\"\"), selection: tabSelection) {")
      && !containerCode.contains("selection: $tab)")
      && tabSelectionSection.contains("if !activatedTabs.contains(next) { activatedTabs.insert(next) }")
      && tabSelectionSection.contains("tab = next"))
if let ins = tabSelectionSection.range(of: "activatedTabs.insert(next)"),
   let flip = tabSelectionSection.range(of: "tab = next") {
    check("activation is recorded before the selection flips, in the same update",
          ins.lowerBound < flip.lowerBound)
} else {
    check("activation is recorded before the selection flips, in the same update", false)
}
check("an activated tab is never deactivated, so visited tabs keep their state",
      occurrenceCount("activatedTabs.insert(", in: containerCode) == 1
      && !containerCode.contains("activatedTabs.remove")
      && !containerCode.contains("activatedTabs.subtract")
      && !containerCode.contains("activatedTabs.intersection")
      && !containerCode.contains("activatedTabs.formUnion"))
check("the segmented Backup / Restore picker and container title remain",
      containerCode.contains("Text(AppLocalized(\"Backup\")).tag(Tab.backup)")
      && containerCode.contains("Text(AppLocalized(\"Restore\")).tag(Tab.restore)")
      && containerCode.contains(".pickerStyle(.segmented)")
      && containerCode.contains(".navigationTitle(LKey(\"Backup & Restore\"))"))
check("the restore child still owns reload tasks that must not run on an unselected tab",
      restore.contains(".compatTask { await reload() }"))

// MARK: - 4. Key fields, titles and actions of the detail are still there

check("remote detail fields remain",
      detailCode.contains("CompatLabeledContent(\"Type\",")
      && detailCode.contains("CompatLabeledContent(\"Name\")")
      && detailCode.contains("CompatLabeledContent(\"Backup folder\")")
      && detailCode.contains("CompatLabeledContent(\"Added\", value: current.createdAt.compat14Formatted("))
check("folder detail fields remain",
      detailCode.contains("CompatLabeledContent(\"Source\", value: f.sourceDisplayName)")
      && detailCode.contains("CompatLabeledContent(\"Can save backups\",")
      && detailCode.contains("CompatLabeledContent(\"Added\", value: f.createdAt.compat14Formatted("))
check("the stored-backups heading remains for both destination kinds",
      occurrenceCount("Text(AppLocalized(\"Backups Stored Here\"))", in: detailCode) == 2)
check("rename stays available with Cancel / Save",
      detailCode.contains(".compatAlert(AppLocalized(\"Rename Destination\"), isPresented: $showRename,")
      && detailCode.contains("CompatAlertAction(AppLocalized(\"Save\"))")
      && detailCode.contains("CompatAlertAction(AppLocalized(\"Cancel\"), role: .cancel)")
      && detailCode.contains("RcloneRemoteStore.update(name: r.name, newName: draftName)"))
check("connection test, edit and remove-destination actions remain",
      detailCode.contains("Text(AppLocalized(\"Test Connection\"))")
      && detailCode.contains("Text(AppLocalized(\"Edit Connection…\"))")
      && detailCode.contains("Text(AppLocalized(\"Remove Destination\"))")
      && detailCode.contains("RcloneConnectionEditor(remote: r)")
      && detailCode.contains("RcloneRemoteStore.remove(name: r.name)")
      && detailCode.contains(".compatConfirmationDialog(AppLocalized(\"Remove this destination?\"),")
      && detailCode.contains("CompatAlertAction(AppLocalized(\"Remove\"), role: .destructive)"))
check("package deletion keeps its confirmation, remote and folder paths, and swipe actions",
      detailCode.contains(".alert(item: $pendingDelete)")
      && detailCode.contains(".alert(item: $pendingFolderDelete)")
      && occurrenceCount("title: Text(AppLocalized(\"Delete this backup file?\"))", in: detailCode) == 2
      && occurrenceCount("primaryButton: .destructive(Text(AppLocalized(\"Delete Backup\")))", in: detailCode) == 2
      && occurrenceCount("CompatSwipeAction(AppLocalized(\"Delete\"), systemImage: CompatSymbol.resolve(\"trash\"), role: .destructive)", in: detailCode) >= 2
      && occurrenceCount(".compatSwipeActions(edge: .trailing, allowsFullSwipe: false)", in: detailCode) >= 2
      && detailCode.contains("try RcloneTransfer.deletePackage(pkg, from: r)")
      && detailCode.contains("try MountedFolderCoordinator.remove(at: url)")
      && occurrenceCount("secondaryButton: .cancel(Text(AppLocalized(\"Cancel\")))", in: detailCode) == 2)
check("scan-state copy remains for loading, empty and unavailable outcomes",
      detailCode.contains("Text(AppLocalized(\"Loading…\"))")
      && detailCode.contains("Text(AppLocalized(\"Looking for backups…\"))")
      && occurrenceCount("Text(AppLocalized(\"No backups found here yet.\"))", in: detailCode) == 2
      && detailCode.contains("? AppLocalized(\"This folder isn't available right now.\")")
      && detailCode.contains("Text(folderUnavailableText)")
      && occurrenceCount("AppLocalized(\"Swipe a backup left to delete it. Deleted backup files cannot be recovered.\")", in: detailCode) == 2)
check("the detail's own sub-sheets keep Cancel / Save",
      occurrenceCount("Button(AppLocalized(\"Cancel\")) { presentationMode.wrappedValue.dismiss() }", in: detailCode) == 2
      && detailCode.contains("Button(AppLocalized(\"Save Here\")) { onPicked(currentDir) }")
      && detailCode.contains("Button(AppLocalized(\"Save\")) { Task { await save() } }"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
