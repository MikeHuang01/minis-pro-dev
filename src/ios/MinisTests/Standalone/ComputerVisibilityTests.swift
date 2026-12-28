#!/usr/bin/env swift
// UserDefaults-backed checks of the shipping session visibility model.
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = try String(contentsOf: root.appendingPathComponent("Views/Chat/AIChatView/Support/ToolPreviewVisibility.swift"), encoding: .utf8)
let body = source.replacingOccurrences(of: "import Combine", with: """
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
""")
let temp = FileManager.default.temporaryDirectory.appendingPathComponent("tool-preview-" + UUID().uuidString)
try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temp) }
let defaultsSuite = "tool-preview-" + UUID().uuidString
let main = temp.appendingPathComponent("main.swift")
try (body + "\nlet defaults = UserDefaults(suiteName: CommandLine.arguments[1])!\n" + #"""
var failures = 0
func expect(_ label: String, _ ok: Bool) {
    if ok { print("PASS " + label) } else { print("FAIL " + label); failures += 1 }
}
let first = ToolPreviewVisibility(defaults: defaults)
first.bind(sessionId: "A", previous: nil)
expect("unopened session stays folded", !first.isExplicitOpen)
first.setOpen(true)
expect("eye opens A and is saved", first.isExplicitOpen && defaults.bool(forKey: ToolPreviewPreferenceStore.key(for: "A")))
let afterHome = ToolPreviewVisibility(defaults: defaults)
afterHome.bind(sessionId: "A", previous: nil)
expect("same session restores after leaving and reloading VM", afterHome.isExplicitOpen)
afterHome.bind(sessionId: "B", previous: "A")
expect("B does not inherit A", !afterHome.isExplicitOpen && !ToolPreviewPreferenceStore.isOpen("B", defaults: defaults))
afterHome.setOpen(true)
afterHome.bind(sessionId: "A", previous: "B")
expect("A to B to A restores only A", afterHome.isExplicitOpen && afterHome.sessionId == "A")
afterHome.setOpen(false)
expect("explicit close hides and persists", !afterHome.isExplicitOpen && !ToolPreviewPreferenceStore.isOpen("A", defaults: defaults))
expect("other session choice unaffected by closing A", ToolPreviewPreferenceStore.isOpen("B", defaults: defaults))
let draft = ToolPreviewVisibility(defaults: defaults)
draft.setOpen(true)
draft.bind(sessionId: "created-A", previous: nil)
expect("draft choice moves to its real ID", draft.isExplicitOpen && ToolPreviewPreferenceStore.isOpen("created-A", defaults: defaults))
let fresh = ToolPreviewVisibility(defaults: defaults)
fresh.bind(sessionId: "created-A", previous: nil)
expect("draft survives relaunch", fresh.isExplicitOpen)
fresh.reset()
expect("clear hides and forgets without disturbing other sessions", !fresh.isExplicitOpen && !ToolPreviewPreferenceStore.isOpen("created-A", defaults: defaults) && ToolPreviewPreferenceStore.isOpen("B", defaults: defaults))
fresh.setOpen(true)
expect("clear leaves session reusable for explicit later choice", fresh.isExplicitOpen)
ToolPreviewPreferenceStore.remove(sessionId: "B", defaults: defaults)
expect("delete forgets only deleted session", !ToolPreviewPreferenceStore.isOpen("B", defaults: defaults) && ToolPreviewPreferenceStore.isOpen("created-A", defaults: defaults))
let blank = ToolPreviewVisibility(defaults: defaults)
blank.setOpen(true)
blank.bind(sessionId: "", previous: nil)
expect("empty or missing ID never shares a key", !blank.isExplicitOpen && !defaults.bool(forKey: ToolPreviewPreferenceStore.key(for: "")))
let a = ToolPreviewVisibility(defaults: defaults)
let b = ToolPreviewVisibility(defaults: defaults)
a.bind(sessionId: "A2", previous: nil); b.bind(sessionId: "A2", previous: nil)
a.setOpen(true)
expect("two views on same session observe same choice", b.isExplicitOpen)
a.setOpen(false)
expect("one eye close is reflected by both views", !a.isExplicitOpen && !b.isExplicitOpen)
exit(failures == 0 ? 0 : 1)
"""#).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
proc.arguments = [main.path, defaultsSuite]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 { exit(proc.terminationStatus) }
let chat = try String(contentsOf: root.appendingPathComponent("Views/Chat/ToolLiveSheet.swift"), encoding: .utf8)
let area = try String(contentsOf: root.appendingPathComponent("Views/Chat/AIChatView/AIChatView+MessagesArea.swift"), encoding: .utf8)
let model = try String(contentsOf: root.appendingPathComponent("Agent/Chat/AIChatViewModel.swift"), encoding: .utf8)
let store = try String(contentsOf: root.appendingPathComponent("Agent/Chat/ChatStore+SessionDeletion.swift"), encoding: .utf8)
let clear = try String(contentsOf: root.appendingPathComponent("Agent/Chat/AIChatViewModel+BackgroundTask.swift"), encoding: .utf8)
var failures = 0
let status = chat.components(separatedBy: "private struct ToolStatusBar: View {").last?.components(separatedBy: "private func move(to idx: Int)").first ?? ""
let checks = [
    ("eye and sheet share session state, no temporary block ID", status.contains("previewState: ToolPreviewVisibility") && status.contains("previewState.setOpen(!visible)") && !status.contains("previewedID")),
    ("live tools stay automatic while explicit open survives completion", status.contains("let visible = previewSettingEnabled && (live || previewState.isExplicitOpen)") && !status.contains("live || previewedID") && chat.contains("facts.indices.contains(idx) && facts[idx].isActive")),
    ("bar receives the view model's state without capturing view model in callbacks", area.contains("previewState: vm.toolPreviewVisibility, onBrowserTakeover: { [vm] in")),
    ("state binds on switch and clears with chat", model.contains("toolPreviewVisibility.bind(sessionId: sessionId, previous: oldValue)") && clear.contains("toolPreviewVisibility.reset()")),
    ("per-session delete cleanup is in storage", store.contains("ToolPreviewPreferenceStore.remove(sessionId: id)")),
    ("both preview sizes stop on disappearance, inactivity or completion", chat.components(separatedBy: ".task(id: scenePhase == .active && isLive ? block.id : nil)").count == 3 && !chat.contains("snapshotTimer")),
    ("slow and stale browser snapshots do not accumulate", chat.contains("while !Task.isCancelled") && chat.contains("!Task.isCancelled, manager === pool.activeManager") && chat.contains("if thumbnail { config.snapshotWidth = 100 }")),
]
for (label, ok) in checks {
    print(ok ? "PASS " + label : "FAIL " + label)
    if !ok { failures += 1 }
}
print(failures == 0 ? "ALL PASSED" : "FAILED")
exit(failures == 0 ? 0 : 1)
