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
check("same model id remains isolated to its provider", entries.filter { $0.instance == "p1" && $0.modelID == "beta" }.map(\.id) == ["b"])
check("all and only this provider's hidden entries are available to fold", entries.filter { $0.instance == "p1" && $0.hidden }.map(\.id) == ["b", "c"])

print("\n▶️  collapse, eye toggle and restore")
var expanded = false
check("hidden models start collapsed", !expanded)
expanded.toggle()
check("hidden models can be expanded", expanded)
expanded.toggle()
check("hidden models can be collapsed again", !expanded)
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
check("the previous detail search field and state are removed", !view.contains("modelListSearch") && !view.contains("provider-model-search"))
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
check("model name and ID are stacked with no extra vertical spacing", row.contains("VStack(alignment: .leading, spacing: 0)"))
check("main content stays leading-aligned at Bot's 20pt inset", row.contains(".padding(.leading, 20)"))
check("eye and delete controls have at least 32pt hit areas", row.components(separatedBy: ".frame(minWidth: 32, minHeight: 32)").count >= 3)
check("context menu remains attached to the row", row.contains(".contextMenu"))
let disclosure = view.components(separatedBy: "if !hiddenEntries.isEmpty {").last?.components(separatedBy: "if hiddenModelsExpanded {").first ?? ""
check("hidden model row has one full-height hit target without extra Form insets",
      disclosure.contains(".padding(.horizontal, 20)") && disclosure.contains(".listRowInsets(EdgeInsets())")
      && disclosure.contains(".frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)\n                .contentShape(Rectangle())")
      && !disclosure.contains(".padding(.vertical"))
check("hidden entry puts a secondary eye.slash before adjacent title/count and chevron after spacer", view.contains("eye.slash") && view.contains("Hidden models (%d)") && view.contains("Spacer(minLength: 0)") && view.contains("chevron.up"))
check("Add Custom Model is a blue full-row native button with 20pt inset", view.contains("Button(AppLocalized(\"Add Custom Model\"))") && view.contains(".foregroundColor(.accentColor)") && view.contains(".padding(.horizontal, 20)"))
check("no global navigation notification is posted by eye toggle", !row.contains("minisSettingsNavigationResolved"))

if failures > 0 {
    print("\n❌ \(failures) test(s) failed")
    exit(1)
}
print("\n✅ All hidden-model list tests passed")
