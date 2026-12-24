#!/usr/bin/env swift
// R19.2 crash regression: on iOS 16.0.x the system Quick Look Share button
// creates its own UIActivityViewController that includes AirDrop, bypassing
// MinisSharePolicy, and crashes in MobileIcons/CoreImage while rendering the
// AirDrop activity icon. The app must host Quick Look itself on affected
// systems with a safe Share button.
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

let share = code(read("Views/Chat/MinisShareSheet.swift"))
let chat = read("Views/Chat/AIChatView/AIChatView.swift")

check("iOS <16.4 excludes AirDrop from the app's share sheets",
      share.contains("controller.excludedActivityTypes = [.airDrop]"))
check("the native Quick Look presenter is gated to fixed iOS versions",
      share.contains("if #available(iOS 16.4, *) {")
      && share.contains("content.quickLookPreview($file)"))
check("affected systems use a hosted Quick Look with a custom toolbar",
      share.contains("content.fullScreenCover(item: $file)")
      && share.contains("SafeDocumentPreviewController")
      && share.contains("addChild(preview)")
      && share.contains("navigationBar.items = [item]"))
check("the custom Share button routes through MinisSharePolicy",
      share.contains("let sheet = MinisSharePolicy.controller(items: [fileURL])")
      && share.contains("present(sheet, animated: true)"))
check("chat document links no longer use the native Quick Look modifier on iOS 16.0.x",
      chat.contains(".modifier(MinisDocumentPreviewPresenter(file: $previewDocumentFile))")
      && !chat.contains(".quickLookPreview($previewDocumentFile)"))

if failures > 0 {
    print("R192QuickLookShareCrashTests FAILED (\(failures))")
    exit(1)
}
print("R192QuickLookShareCrashTests passed")
