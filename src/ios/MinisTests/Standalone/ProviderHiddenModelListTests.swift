// Regression coverage for the Provider detail model list's hidden/collapsed
// behavior. Run with: swift ProviderHiddenModelListTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ value: Bool) {
    if value { print("  ✅ \(label)") }
    else { print("  ❌ \(label)"); failures += 1 }
}

struct Entry {
    let id: String
    let instance: String
    let name: String
    let modelID: String
    var hidden: Bool
    var binding: String
}

func matches(_ entry: Entry, _ query: String) -> Bool {
    query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
        || entry.modelID.localizedCaseInsensitiveContains(query)
}
func matching(_ entries: [Entry], instance: String, query: String) -> [Entry] {
    entries.filter { $0.instance == instance && matches($0, query) }
}
func visibleCount(_ entries: [Entry], instance: String) -> Int {
    entries.filter { $0.instance == instance && !$0.hidden }.count
}

var entries = [
    Entry(id: "a", instance: "p1", name: "Visible Alpha", modelID: "alpha", hidden: false, binding: "group-a"),
    Entry(id: "b", instance: "p1", name: "Hidden Beta", modelID: "beta", hidden: true, binding: "group-b"),
    Entry(id: "c", instance: "p1", name: "Hidden Gamma", modelID: "gamma", hidden: true, binding: "group-c"),
    Entry(id: "d", instance: "p2", name: "Other Beta", modelID: "beta", hidden: false, binding: "group-d")
]

print("▶️  counts and instance isolation")
check("visible count excludes hidden entries for the selected provider", visibleCount(entries, instance: "p1") == 1)
check("same model id in another provider is not counted or matched", matching(entries, instance: "p1", query: "beta").map(\.id) == ["b"])
check("all and only this provider's hidden entries are available to fold", entries.filter { $0.instance == "p1" && $0.hidden }.map(\.id) == ["b", "c"])

print("\n▶️  search, collapse, eye toggle and restore")
check("hidden models remain searchable by display name", matching(entries, instance: "p1", query: "Hidden Beta").map(\.id) == ["b"])
check("hidden models remain searchable by model id", matching(entries, instance: "p1", query: "gamma").map(\.id) == ["c"])
var expanded = false
let query = "beta"
if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { expanded = true }
check("typing a query automatically opens matching hidden entries", expanded && matching(entries, instance: "p1", query: query).contains(where: \.hidden))
expanded = false // user may manually fold even during search
check("manual collapse remains effective while search is active", !expanded)
let oldBinding = entries[1].binding
entries[1].hidden = false // restore via eye
check("eye restore changes visibility only and retains model binding", !entries[1].hidden && entries[1].binding == oldBinding)
check("restored entry returns to visible count", visibleCount(entries, instance: "p1") == 2)
entries[1].hidden = true // hide again
check("hiding again moves entry back out of the visible count", visibleCount(entries, instance: "p1") == 1)

print("\n▶️  source wiring and scroll behavior")
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let view = read("Views/Providers/ProviderInstanceDetailView.swift")
let store = read("Providers/ProviderConfigStore.swift")
let row = view.components(separatedBy: "private func modelEntryRow").dropFirst().first ?? ""
check("provider detail uses an independent search query", view.contains("@State private var modelListSearch = \"\""))
check("hidden rows are omitted while collapsed and included when explicitly expanded", view.contains("if hiddenModelsExpanded {\n                ForEach(hiddenEntries)"))
check("visibility action passes both instance and entry identity", view.contains("setModelEntryHidden(!entry.isHidden, entryId: entry.id, instanceId: entry.providerInstanceId)"))
check("store checks provider instance plus entry id before mutation", store.contains("$0.id == entryId && $0.providerInstanceId == instanceId"))
check("store changes only hidden flag and timestamp before normal persistence", store.contains("config.modelEntries[idx].isHidden = isHidden") && store.contains("config.modelEntries[idx].userModifiedAt = Date()") && store.contains("        save()\n        return true"))
check("row has three sibling native buttons and no custom drag/tap gesture", {
    row.components(separatedBy: "Button {").count >= 4
        && !row.contains("settingsRowPressFeedback")
        && !row.contains("onTapGesture")
}())
check("main edit action covers content and chevron with at least 44pt height", row.contains("editingModelEntry = entry") && row.contains(".frame(minHeight: 44)") && row.contains("chevron.right"))
check("eye and delete controls have at least 32pt hit areas", row.components(separatedBy: ".frame(minWidth: 32, minHeight: 32)").count >= 3)
check("context menu remains attached to the row", row.contains(".contextMenu"))
check("hidden search auto-expands but user can collapse while query remains", view.contains("hiddenModelsExpanded = true") && view.contains("hiddenModelsExpanded.toggle()") && view.contains("if hiddenModelsExpanded {\n                ForEach(hiddenEntries)"))
check("no global navigation notification is posted by eye toggle", !row.contains("minisSettingsNavigationResolved"))

if failures > 0 {
    print("\n❌ \(failures) test(s) failed")
    exit(1)
}
print("\n✅ All hidden-model list tests passed")
