#!/usr/bin/env swift
// R16 (2026-12-21): tapping a skill in Settings > Skills froze and exited the
// app on iOS 16.0.2. The row was a closure NavigationLink inside the List whose
// destination (SkillDetailView) ran a FileManager enumerator and
// store.listSkillFiles from `body` on every render.
//
// These source contracts pin the minimal fix:
//  - the row opens the detail through a lazy sheet, not a closure NavigationLink
//  - the Toggle stays a sibling of the detail Button so it still toggles alone
//  - SkillDetailView snapshots its disk/DB-derived values into @State on
//    appearance and refreshes them after mutating actions; `body` only reads state
//  - file rows still push inside the sheet's own CompatNavigationStack and
//    refresh the parent snapshot after a successful save
//
// Device behavior (first-frame latency, Toggle hit-testing) still needs a real
// iPhone run; syntax is checked separately with tree-sitter-swift.
//
// Run: swift R15SkillsFreezeTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func section(_ text: String, from start: String, to end: String) -> String? {
    guard let startRange = text.range(of: start),
          let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else { return nil }
    return String(text[startRange.lowerBound..<endRange.lowerBound])
}

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let skills = readIOS("Views/Skills/SkillsManagementView.swift")
check("SkillsManagementView.swift was found", !skills.isEmpty)

// MARK: 1. Row -> lazy sheet (no closure NavigationLink destination in the List row)

let root = section(skills, from: "struct SkillsManagementView: View {", to: "private func forceSyncAllSkills()") ?? ""
let row = section(root, from: "ForEach(filteredSkills) { skill in", to: ".onDelete { offsets in") ?? ""
check("the Skills row source was found", !row.isEmpty)
check("SkillsManagementView uses the enclosing route callback and holds no modal selection state",
      root.contains("var onOpenSkill: ((String) -> Void)? = nil")
      && !root.contains("selectedSkillForDetail"))
check("the skill row no longer pushes a closure NavigationLink destination",
      !row.contains("NavigationLink {") && !row.contains("NavigationLink(destination:"))
check("the row's detail opener is a plain Button that routes the skill id",
      row.contains("Button {")
      && row.contains("if let onOpenSkill { onOpenSkill(skill.id) }")
      && row.contains("} label: {")
      && row.contains(".buttonStyle(.plain)"))
check("the row keeps the name, source badge, 2-line description and the Toggle",
      row.contains("Text(skill.name).font(.body)")
      && row.contains("importSourceBadge(skill.importSource)")
      && row.contains(".lineLimit(2)")
      && row.contains("Toggle(AppLocalized(\"\"), isOn: Binding("))
check("the Toggle is a sibling after the Button (not inside its label) and still writes the store",
      row.contains("                    .buttonStyle(.plain)\n                    Toggle(AppLocalized(\"\"), isOn: Binding(\n                        get: { skill.isEnabled },\n                        set: { store.setEnabled(skill.id, enabled: $0) }\n                    ))\n                    .labelsHidden()"))
check("the disclosure chevron stays for sighted users, is hidden from VoiceOver and opens the detail",
      row.contains("Image(systemName: CompatSymbol.resolve(\"chevron.right\"))")
      && row.contains(".onTapGesture { onOpenSkill?(skill.id) }")
      && row.contains(".accessibilityHidden(true)"))
check("the source URL context menu and swipe-to-delete stay on the row",
      row.contains(".modifier(SkillSourceURLContextMenu(url: skill.importSource.copyableURL) {")
      && root.contains(".onDelete { offsets in"))
check("detail opens through the enclosing Settings navigation callback",
      root.contains("var onOpenSkill: ((String) -> Void)? = nil")
      && root.contains("onOpenSkill(skill.id)"))
check("the existing import sheet and skills browser presentations are untouched",
      root.contains(".sheet(isPresented: $showImportSheet) {\n            ImportSkillSheet()\n        }")
      && root.contains(".fullScreenCover(isPresented: $showSkillsBrowser, onDismiss: {")
      && root.contains("MinisSkillsBrowserView()"))
// [R16-skills-list-refresh] R16 replaced the browser-dismiss `store.reload()`
// with the async, coalesced entry point.
check("the skills browser still refreshes the list on dismissal, via the async path",
      root.contains("store.reload(reason: \"browser.dismiss\")"))

// MARK: 2. SkillDetailView body reads snapshots only

let detail = section(skills, from: "struct SkillDetailView: View {", to: "// MARK: - Skill File Detail View") ?? ""
let detailBody = section(detail, from: "    var body: some View {", to: "    private func usageFrequencyLabel(") ?? ""
check("SkillDetailView source and body were found", !detail.isEmpty && !detailBody.isEmpty)
// [R16-skills-detail-snapshot] R16 replaced the four separate @State fields
// with ONE snapshot value so a refresh publishes once, never half-applied.
check("detail holds the modification date, file list, usage and body preview in one snapshot @State",
      detail.contains("@State private var snapshot: SkillDetailSnapshot = .empty")
      && detail.contains("@State private var snapshotGeneration = 0"))
check("the old body-side computed disk/store readers are gone",
      !detail.contains("private var latestFileModDate: Date? {")
      && !detail.contains("private var skillFiles: [String] {")
      && !detail.contains("private var bodyPreview: String {"))
check("SkillDetailView.body no longer enumerates disk or reads the store's file list/usage",
      !detailBody.contains("FileManager.default.enumerator")
      && !detailBody.contains("fm.enumerator")
      && !detailBody.contains("store.listSkillFiles(")
      && !detailBody.contains("store.usageFrequency("))
check("detail body renders the snapshotted state",
      detailBody.contains("if let modDate = snapshot.disk.latestModDate {")
      && detailBody.contains("Text(usageFrequencyLabel(snapshot.usageFrequency))")
      && detailBody.contains("if !snapshot.bodyPreview.isEmpty {")
      && detailBody.contains("Text(snapshot.bodyPreview)")
      && detailBody.contains("ForEach(snapshot.disk.files, id: \\.self) { relativePath in"))
let reload = section(detail, from: "private func reloadDetailSnapshot() {", to: "/// First 5 non-empty lines of the skill body") ?? ""
check("reloadDetailSnapshot reads the disk half on a background task and publishes once",
      !reload.isEmpty
      && reload.contains("store.skillSearchDirectories(for: skillId)")
      && reload.contains("SkillSnapshotWorker.readDiskDetail(libraryDir: directories.library,")
      && reload.contains("await Task.detached(priority: .userInitiated)")
      && reload.contains("guard generation == snapshotGeneration else {")
      && reload.contains("if next != snapshot { snapshot = next }")
      && !reload.contains("store.listSkillFiles("))
check("the snapshot is loaded when the detail appears, and the appear is breadcrumbed",
      detail.contains(".onAppear {\n            refreshUpdatedAgo()\n            CrashBreadcrumbs.record(\"skills.detail.appear\",")
      && detail.contains("reloadDetailSnapshot()\n        }")
      && detail.contains(".onDisappear {")
      && detail.contains("CrashBreadcrumbs.record(\"skills.detail.hide\","))
check("rescan refreshes the snapshot",
      detail.contains("store.rescanFromDisk(skillId)\n                        refreshUpdatedAgo()\n                        reloadDetailSnapshot()"))
check("Update from URL refreshes the snapshot when the task finishes",
      detail.contains("isUpdating = false\n            refreshUpdatedAgo()\n            reloadDetailSnapshot()"))
check("the file picker import/update path refreshes the snapshot",
      detail.contains("                refreshUpdatedAgo()\n                reloadDetailSnapshot()\n            }\n        }\n        .compatAlert(AppLocalized(\"Delete Skill\")"))
check("renaming refreshes the snapshot",
      detail.contains("store.renameSkill(skillId, newName: newName)\n        refreshUpdatedAgo()\n        reloadDetailSnapshot()"))

// MARK: 3. File rows still push and refresh the parent snapshot after save

check("detail file rows keep pushing SkillFileDetailView inside the sheet's stack and refresh the snapshot",
      detail.contains("NavigationLink {\n                            SkillFileDetailView(skillId: skillId, relativePath: relativePath) {\n                                refreshUpdatedAgo()\n                                reloadDetailSnapshot()\n                            }\n                        } label: {"))
let fileDetail = section(skills, from: "private struct SkillFileDetailView: View {", to: "// MARK: - Minis Skills Browser") ?? ""
let fileEditor = readIOS("Views/Skills/SkillFileEditorView.swift")
check("SkillFileDetailView notifies the detail after a successful save",
      fileDetail.contains("var onSaved: () -> Void = {}")
      && fileDetail.contains("SkillFileEditorView(skillId: skillId, relativePath: relativePath, onSaved: onSaved)")
      && fileEditor.contains("try SkillStore.shared.writeSkillFile(skillId, relativePath: relativePath, content: content)")
      && fileEditor.contains("            onSaved()\n        } catch {"))
check("file editor owns text, dirty state, save and alerts entirely in UIKit",
      fileEditor.contains("struct SkillFileEditorView: UIViewControllerRepresentable")
      && fileEditor.contains("final class SkillFileEditorViewController: UIViewController, UITextViewDelegate")
      && fileEditor.contains("private let textView = UITextView()")
      && fileEditor.contains("private let saveButton = UIButton(type: .system)")
      && fileEditor.contains("UIAlertController(title: AppLocalized(\"Error\")")
      && !fileDetail.contains("@State")
      && !fileDetail.contains("@ObservedObject")
      && !fileDetail.contains("@Binding")
      && !fileDetail.contains(".toolbar")
      && !fileDetail.contains(".onAppear")
      && !fileDetail.contains("TextEditor(text: $content)")
      && !fileDetail.contains(".onChange(of: content)"))
check("file open/load/edit/save/disappear phases have local breadcrumbs",
      fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.load.start\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.load.end\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.didAppear\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.edit.first\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.saved\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.disappear\""))
check("detail Done delegates to route pop while retaining standalone dismiss fallback",
      detail.contains("if let onDone { onDone() }")
      && detail.contains("else { presentationMode.wrappedValue.dismiss() }"))

if failures > 0 {
    print("R15SkillsFreezeTests FAILED (\(failures))")
    exit(1)
}
print("R15SkillsFreezeTests passed")
