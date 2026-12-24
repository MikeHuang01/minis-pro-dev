#!/usr/bin/env swift
// R19.3 hotfix regression: tapping "AI 服务商定义文件" on iOS 16.0.2 did not
// crash immediately; it hung the main thread for 27 s and was SIGKILLed
// (crash-20261224-180505.log). ProviderDefinitionViews refreshed its @State by
// also assigning a fresh UUID to an `.id(...)` modifier, so onAppear → reload →
// new view identity → onAppear repeated without bound. The refresh must only
// update snapshots and keep the view identity stable.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func code(_ text: String) -> String {
    text.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let view = code(read("Views/Providers/ProviderDefinitionViews.swift"))
check("definition page has no identity churn in its refresh path",
      !view.contains(".id(refreshId)") && !view.contains("refreshId = UUID()"))
check("the list still refreshes on appear and after mutations",
      view.contains(".onAppear { reload() }")
      && view.contains("definitions = ProviderDefinitionRuntime.shared.definitions")
      && view.contains("entries = ProviderDefinitionRuntime.shared.entries"))
check("refresh is only state assignment (no recursive trigger)",
      !view.contains("reload(); reload()") && !view.contains("onChange(of: definitions)"))
check("runtime state operations are serialized on one queue",
      code(read("Providers/ProviderDefinitionRuntime.swift")).contains("queue.sync { load()"))
check("provider list still exposes the definition entry",
      code(read("Views/Providers/ProviderInstancesView.swift")).contains("ProviderDefinitionViews") || read("Views/Providers/ProviderInstancesView.swift").contains("ProviderDefinitionViews"))

if failures > 0 {
    print("R193ProviderDefinitionHangTests FAILED (\(failures))")
    exit(1)
}
print("R193ProviderDefinitionHangTests passed")
