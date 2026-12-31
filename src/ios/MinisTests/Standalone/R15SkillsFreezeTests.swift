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
let skillsInfo = section(root, from: "List {", to: "if store.skills.isEmpty") ?? ""
check("the skills info card uses the English key, native divider and verified disclosure limits",
      skillsInfo.contains("AppLocalized(\"How the agent reads skills\")")
      && skillsInfo.contains("Divider()")
      && skillsInfo.contains("up to 20 skills, with each description capped at 200 characters")
      && skillsInfo.contains("SKILL.md after that skill is triggered"))
check("skills are grouped in one compact section",
      root.contains("Section {\n                ForEach(filteredSkills) { skill in"))
check("SkillsManagementView uses the enclosing route callback and holds no modal selection state",
      root.contains("var onOpenSkill: ((String) -> Void)? = nil")
      && !root.contains("selectedSkillForDetail"))
check("the skill row no longer pushes a closure NavigationLink destination",
       !row.contains("NavigationLink {") && !row.contains("NavigationLink(destination:"))
check("the row's detail opener routes the skill id through the native button",
       row.contains("Button {")
       && row.contains("if let onOpenSkill { onOpenSkill(skill.id) }")
       && row.contains("} label: {")
       && row.contains(".buttonStyle(SkillRowSelectionStyle())")
       && row.contains(".listRowInsets(EdgeInsets())"))
 check("the row keeps the name, single source badge, 2-line description and the Toggle",
       row.contains("Text(skill.name).font(.body)")
       && row.contains("sourceBadge(for: skill)")
      && row.contains(".lineLimit(2)")
      && row.contains("Toggle(AppLocalized(\"\"), isOn: Binding("))
let buttonStyleEnd = row.range(of: ".buttonStyle(SkillRowSelectionStyle())")?.upperBound
let toggleStart = row.range(of: "Toggle(AppLocalized(\"\"), isOn: Binding(")?.lowerBound
check("the Toggle remains outside the detail Button label and still writes the store",
       buttonStyleEnd != nil && toggleStart != nil && buttonStyleEnd! < toggleStart!
       && row.contains("set: { store.setEnabled(skill.id, enabled: $0) }"))
check("the native Button press preference paints the full row without an extra gesture",
       row.contains(".modifier(SkillRowFill())")
       && row.contains(".listRowInsets(EdgeInsets())")
       && skills.contains(".preference(key: SkillRowPressed.self, value: configuration.isPressed)")
       && skills.contains("content.backgroundPreferenceValue(SkillRowPressed.self)")
       && !row.contains("settingsRowPressFeedback()"))
check("the disclosure chevron stays for sighted users, is hidden from VoiceOver and opens the detail",
      row.contains("Image(systemName: CompatSymbol.resolve(\"chevron.right\"))")
      && row.contains("onOpenSkill?(skill.id)") && !row.contains(".onTapGesture")
      && row.contains(".frame(width: 44, height: 44)")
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

// MARK: 3. A path-only route, bounded viewport and independently hosted editor

let fileRow = section(detail, from: "Section(header: Text(LKey(\"Files\"))) {", to: "if let updateError {") ?? ""
check("the file row is a plain Button, not a NavigationLink destination in the List",
      !fileRow.isEmpty
      && fileRow.contains("SettingsActionButton {")
      && fileRow.contains("onOpenFile(relativePath)")
      && !fileRow.contains("NavigationLink")
      && !fileRow.contains("SkillFileDetailView"))
check("the parent refreshes its snapshot on return, not while laying out the file row",
      detail.contains(".onAppear {\n            refreshUpdatedAgo()")
      && detail.contains("reloadDetailSnapshot()\n        }\n        .onDisappear")
      && !fileRow.contains("readSkillFile("))
let fileEditor = readIOS("Views/Skills/SkillFileEditorView.swift")
check("the SwiftUI bridge cannot measure file contents through a text binding or a second stack",
      fileEditor.contains("struct SkillPreviewViewport: UIViewControllerRepresentable")
      && fileEditor.contains("return CGSize(width: width, height: height)")
      && fileEditor.contains("func updateUIViewController(_ controller: SkillFilePreviewViewController, context: Context) {}")
      && !fileEditor.contains("@Binding") && !fileEditor.contains("@ObservedObject")
      && !fileEditor.contains("struct SkillFileEditorView")
      && !fileEditor.contains("NavigationStack")
      && !fileEditor.contains("NavigationView"))
check("only editing opens a full-screen navigation controller",
      fileEditor.contains("func editTapped()")
      && fileEditor.contains("let nav = UINavigationController(rootViewController: editor)")
      && fileEditor.contains("nav.modalPresentationStyle = .fullScreen")
      && fileEditor.contains("present(nav, animated: true)")
      && !fileEditor.contains("UINavigationController(rootViewController: preview)"))
check("the preview is read-only and paginated before any editable text view exists",
      fileEditor.contains("final class SkillFilePreviewViewController: UIViewController")
      && fileEditor.contains("class SkillTextCell: UITableViewCell")
      && fileEditor.contains("let contentLabel = UILabel()")
      && fileEditor.contains("tableView.dequeueReusableCell(withIdentifier: \"chunk\", for: indexPath)")
      && fileEditor.contains("SkillFilePaginator.paginate(loaded)")
      && fileEditor.contains("static let pageCharBudget = 2000")
      && !fileEditor.contains("textView.text = loaded"))
check("the controlled editor is created only from Edit and still writes through the store",
      fileEditor.contains("final class SkillFileEditorViewController: UIViewController, UITextViewDelegate")
      && fileEditor.contains("private let textView = UITextView()")
      && fileEditor.contains("private let saveButton = UIButton(type: .system)")
      && fileEditor.contains("try SkillStore.shared.writeSkillFile(skillId, relativePath: relativePath, content: content)")
      && fileEditor.contains("UIAlertController(title: AppLocalized(\"Error\")")
      && fileEditor.contains("guard isEditableSize else {"))
check("dirty state gates Save and an unsaved edit is confirmed before leaving",
      fileEditor.contains("let dirty = (textView.text ?? \"\") != baselineText")
      && fileEditor.contains("saveButton.isHidden = !dirty")
      && fileEditor.contains("saveButton.isEnabled = dirty && !isSaving")
      && fileEditor.contains("AppLocalized(\"Unsaved changes\")"))
check("file open/load/edit/save/disappear phases have local breadcrumbs",
      fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.load.start\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.load.end\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.didAppear\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.page\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.layout\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.memory\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.edit.first\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.saved\"")
      && fileEditor.contains("CrashBreadcrumbs.record(\"skills.file.disappear\""))
check("diagnostics never log file content, only hashes and counts",
      fileEditor.contains("chars=\\(stats.utf16Count) lines=\\(stats.lineCount) maxLine=\\(stats.maxLineLength)")
      && !fileEditor.contains("detail: page.text")
      && !fileEditor.contains("detail: loaded"))
check("detail inherits the native Back button; only confirmed deletion explicitly dismisses it",
      !detail.contains("onDone") && !detail.contains(".navigationBarBackButtonHidden")
      && detail.contains("pendingDelete = skill")
      && detail.contains("presenting: pendingDelete")
      && detail.contains("try store.deleteSkill(target)\n                    presentationMode.wrappedValue.dismiss()\n                } catch {")
      && detail.contains("updateError = error.localizedDescription"))
check("localized detail labels do not rely on CompatLabeledContent translating strings",
      ["Version", "Last Modified", "Source"].allSatisfy { detail.contains("CompatLabeledContent(AppLocalized(\"\($0)\")") })
let sourceBadge = section(skills, from: "private func sourceBadge(", to: "enum DisplayOrigin") ?? ""
let originLogic = section(skills, from: "static func displayOrigin(", to: "private struct SkillRowPressed:") ?? ""
let skillStore = readIOS("Agent/Session/SkillStore.swift")
check("the row shows a single source badge, not a name-keyword function badge",
       row.contains("sourceBadge(for: skill)")
       && !row.contains("skillFunctionBadge")
       && !skills.contains("skillFunctionBadge")
       && !skills.contains("identity.contains("))
check("icon is projected only from the real importSource",
       sourceBadge.contains("Self.displayOrigin(for: skill)")
       && sourceBadge.contains("case .url:")
       && sourceBadge.contains("case .builtInBot:")
       && sourceBadge.contains("case .fileOrSession:")
       && !sourceBadge.contains("skill.name")
       && !sourceBadge.contains("skill.description"))
check("built-in bot is a green line-art cube; file and session are a yellow doc; URL is a link",
       sourceBadge.contains("CompatSymbol.resolve(\"cube\")")
       && !sourceBadge.contains("CompatSymbol.resolve(\"square.fill\")")
       && sourceBadge.contains(".foregroundColor(.green)")
       && sourceBadge.contains("CompatSymbol.resolve(\"doc\")")
       && sourceBadge.contains(".foregroundColor(.yellow)")
       && sourceBadge.contains("CompatSymbol.resolve(\"link\")")
       && sourceBadge.contains(".foregroundColor(.blue)"))
check("bundled maps to the bot origin, plain sources fall through to the doc",
       originLogic.contains("if case .bundled = skill.importSource { return .builtInBot }")
       && originLogic.contains("if case .url = skill.importSource { return .url }")
       && originLogic.contains("return .fileOrSession"))
check("a legacy session row is restored as bot ONLY from a full shipped-body match",
       originLogic.contains("if isRestoredBundledBot(skill) { return .builtInBot }")
       && originLogic.contains("guard isSessionSource(skill.importSource) else { return false }")
       && originLogic.contains("SkillStore.matchesShippedSkillCreatorBody(skill)"))
check("name / version / description are NOT accepted as built-in proof",
       !originLogic.contains("skill.version")
       && !originLogic.contains("skill.description")
       && !originLogic.contains("skill.name")
       && !skills.contains("bundledBotDescriptionPrefix"))
// Scope the "no disk read" half to the matcher itself: SkillStore.swift
// legitimately uses FileManager / contentsOfFile elsewhere (snapshot reads,
// disk scans), so a whole-file ban was testing the wrong thing.
let bodyMatcher = section(skillStore, from: "nonisolated static func matchesShippedSkillCreatorBody(",
                          to: "// MARK: - One-time Migration") ?? ""
check("the shipped-body matcher source was found", !bodyMatcher.isEmpty)
check("body match compares in-memory state against the shipped body, never a disk read",
       skillStore.contains("nonisolated static func matchesShippedSkillCreatorBody(_ skill: Skill) -> Bool")
       && skillStore.contains("nonisolated private static let shippedSkillCreatorBody: String =\n        parse(skillMD: skillCreatorContent).body")
       && bodyMatcher.contains("let shipped = Self.shippedSkillCreatorBody")
       && bodyMatcher.contains("guard skill.body.utf8.count == shipped.utf8.count else { return false }")
       && bodyMatcher.contains("return skill.body == shipped")
       // Only the in-memory body is compared; metadata text can never stand in.
       && bodyMatcher.contains("skill.body")
       && !bodyMatcher.contains("skill.name")
       && !bodyMatcher.contains("skill.version")
       && !bodyMatcher.contains("skill.description")
       // No filesystem / bundle access inside the matcher or the cached
       // shipped-body initializer it reads.
       && !bodyMatcher.contains("FileManager")
       && !bodyMatcher.contains("contentsOfFile")
       && !bodyMatcher.contains("Data(contentsOf:")
       && !bodyMatcher.contains("readSkillContent")
       && !bodyMatcher.contains("Bundle"))
check("the shipped body is parsed ONCE, not per row / per scroll tick",
       // exactly one definition of the cached shipped body
       skillStore.components(separatedBy: "shippedSkillCreatorBody: String =").count - 1 == 1
       // and the matcher reads the cache, never re-parses
       && !skillStore.contains("let shipped = parse(")
       // parse is a pure nonisolated function so the list render can call it
       // from any context (no main-actor hop, no Swift 6 isolation error)
       && skillStore.contains("nonisolated static func parse(skillMD rawContent: String) -> ParsedSkillMD")
       && skillStore.contains("nonisolated private static let skillCreatorContent"))
check("the restore is display-only and never rewrites persisted provenance",
       !originLogic.contains(".session =")
       && !originLogic.contains("dbUpdate")
       && !skills.contains("importSource = .bundled"))
check("VoiceOver keeps the real origin even when the icon is restored",
       sourceBadge.contains("Self.botAccessibilityLabel(for: skill)")
       && originLogic.contains("return AppLocalized(\"Session copy of a built-in skill\")")
       && originLogic.contains("return AppLocalized(\"Built-in\")"))

if failures > 0 {
    print("R15SkillsFreezeTests FAILED (\(failures))")
    exit(1)
}
print("R15SkillsFreezeTests passed")
