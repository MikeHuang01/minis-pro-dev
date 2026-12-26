#!/usr/bin/env swift
// [T-backup-restore-localization] String-based compatibility wrappers do not
// localize their arguments themselves. Keep the restore screen's labels and
// alert actions on the AppLocalized path so the string catalog is consulted.
//
// Run: swift BackupRestoreLocalizationTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    if condition { print("  ✅ \(label)") }
    else { print("  ❌ \(label)"); failures += 1 }
}

func source(_ rel: String) -> String {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

let view = source("Views/Settings/BackupRestoreView.swift")
let catalog = source("Localizable.xcstrings")
guard !view.isEmpty, !catalog.isEmpty,
      let data = catalog.data(using: .utf8),
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let strings = root["strings"] as? [String: Any] else {
    print("  ❌ sources not readable or catalog invalid")
    exit(1)
}

print("▶️  Restore-screen wrapper calls use AppLocalized")
for pattern in [
    #"\.compatAlert\(AppLocalized\("Restore this backup\?"\)"#,
    #"CompatAlertAction\(AppLocalized\("Restore"\)\)"#,
    #"CompatAlertAction\(AppLocalized\("Cancel"\), role: \.cancel\)"#,
    #"CompatLabeledContent\(AppLocalized\("Created"\)"#,
    #"CompatLabeledContent\(AppLocalized\("Data as of"\)"#,
    #"CompatLabeledContent\(AppLocalized\("From"\)"#,
    #"CompatLabeledContent\(AppLocalized\("Restored"\)"#,
    #"CompatLabeledContent\(AppLocalized\("Updated"\)"#,
    #"CompatLabeledContent\(AppLocalized\("Already up to date"\)"#,
    #"CompatLabeledContent\(AppLocalized\("Unreadable"\)"#,
    #"CompatLabeledContent\(AppLocalized\("API keys restored"\)"#,
    #"AppLocalized\("Not included \(%lld file\(s\) listed\)"\)"#,
    #"AppLocalized\("%lld files"\)"#,
    #"SecureField\(AppLocalized\("Passphrase"\)"#,
] {
    check("localized wrapper: \(pattern)", view.range(of: pattern, options: .regularExpression) != nil)
}

print("\n▶️  Requested keys have Simplified Chinese catalog entries")
for key in ["Created", "Data as of", "From", "Restore this backup?", "Cancel", "Restore",
            "Not included (%lld file(s) listed)", "%lld files"] {
    let entry = strings[key] as? [String: Any]
    let localizations = entry?["localizations"] as? [String: Any]
    let chinese = localizations?["zh-Hans"] as? [String: Any]
    let unit = chinese?["stringUnit"] as? [String: Any]
    let value = unit?["value"] as? String ?? ""
    check("\(key) → \(value)", !value.isEmpty && value != key)
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)") }
exit(failures == 0 ? 0 : 1)
