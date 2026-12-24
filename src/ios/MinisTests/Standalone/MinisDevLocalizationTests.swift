#!/usr/bin/env swift
// Run with `swift src/ios/MinisTests/Standalone/MinisDevLocalizationTests.swift`.
// Foundation only: compare the UI and installer call sites with the real catalog.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) throws -> String {
    try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
}
func section(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
        fatalError("Missing MinisDev source section: \(start) … \(end)")
    }
    return String(text[a.lowerBound..<b.lowerBound])
}
func matches(_ pattern: String, in text: String, group: Int = 0) -> [String] {
    let regex = try! NSRegularExpression(pattern: pattern)
    let input = text as NSString
    return regex.matches(in: text, range: NSRange(location: 0, length: input.length))
        .map { input.substring(with: $0.range(at: group)) }
}

let view = try source("Views/Rootfs/RootfsManagementView.swift")
let rootfs = try source("iSH/RootfsManager.swift")
let ui = section(view, from: ".fileImporter(isPresented: $showMinisDevFileImporter", to: "func install()")
let metadata = section(rootfs, from: "func registerManagedSubtreeInMetaDB(", to: "func ensureParentDirsInMetaDB(")
let installer = section(rootfs, from: "enum MinisDevEnvironmentInstaller {", to: "private static func writeRootfsIntegrationGuide(")
let errors = section(installer, from: "enum InstallError: LocalizedError", to: "private static var rootHostURL:")
let all = [ui, metadata, installer].joined(separator: "\n")
let keys = Set(matches(#"(?:AppLocalized|LKey)\("([^"\n]+)"\)"#, in: all, group: 1))
let data = try Data(contentsOf: ios.appendingPathComponent("Localizable.xcstrings"))
let catalog = try JSONSerialization.jsonObject(with: data) as! [String: Any]
let strings = catalog["strings"] as! [String: Any]

precondition(catalog["sourceLanguage"] as? String == "en")
for key in ["MinisDev Build Environment", "Not Deployed", "Choose MinisDev from Files",
            "MinisDev remote link", "Download and Deploy",
            "Deploy MinisDev Environment?", "Replace MinisDev Environment?", "Remove MinisDev Environment?",
            "Verifying SHA-256…", "MinisDev environment removed."] {
    precondition(keys.contains(key), "Missing localized MinisDev call site: \(key)")
}
for prefix in ["Imports environment.zip or MinisDevOfflineKit.tar.gz from Files.", "To deploy or remove this environment", "Environment deployed, but",
               "Replace the managed environment with kit", "Deploy kit %@", "Wrong archive size"] {
    precondition(keys.contains(where: { $0.hasPrefix(prefix) }), "Missing message: \(prefix)")
}
precondition(matches(#"progress\(AppLocalized\("#, in: installer).count >= 8)
precondition(!errors.contains("return \""), "Unlocalized installer error")
for literal in ["progress(\"", "InstallError.invalidPayload(\"", "InstallError.metadata(\"",
                "return .invalidManaged(\"", "NSLocalizedDescriptionKey: \"", "showMinisDevError(\""] {
    precondition(!all.contains(literal), "Unlocalized MinisDev message: \(literal)")
}

// [T-minisdev-header-casing] The card's Section header is rendered by a List,
// whose inset-grouped style uppercases header text — on device the Chinese
// title read "MINISDEV 构建环境". The catalog keeps the product's own casing
// ("MinisDev环境构建" / "MinisDev環境構建"), and the view opts out of the
// transform with `.textCase(nil)`; both halves are required, so pin both.
let header = section(view, from: "private var minisDevSection: some View {", to: "minisDevStatusRow")
precondition(!header.isEmpty, "Missing MinisDev section header")
precondition(header.contains("Text(LKey(\"MinisDev Build Environment\")).textCase(nil)"),
             "MinisDev header must opt out of the section-header uppercase transform")
func translatedValue(_ key: String, _ language: String) -> String? {
    let entry = strings[key] as? [String: Any]
    let localizations = entry?["localizations"] as? [String: Any]
    let row = localizations?[language] as? [String: Any]
    let unit = row?["stringUnit"] as? [String: String]
    return unit?["state"] == "translated" ? unit?["value"] : nil
}
precondition(translatedValue("MinisDev Build Environment", "en") == "MinisDev Build Environment",
             "English stays the key text")
precondition(translatedValue("MinisDev Build Environment", "zh-Hans") == "MinisDev环境构建",
             "Simplified Chinese header casing changed")
precondition(translatedValue("MinisDev Build Environment", "zh-Hant") == "MinisDev環境構建",
             "Traditional Chinese header casing changed")

for key in keys.sorted() {
    let entry = strings[key] as? [String: Any]
    let translations = entry?["localizations"] as? [String: Any]
    for language in ["en", "zh-Hans", "zh-Hant"] {
        let row = translations?[language] as? [String: Any]
        guard let unit = row?["stringUnit"] as? [String: String], unit["state"] == "translated",
              let value = unit["value"], !value.isEmpty else { fatalError("Missing \(language): \(key)") }
        precondition(language == "en" ? value == key : !matches(#"\p{Han}"#, in: value).isEmpty,
                     "Unexpected \(language) translation: \(key)")
        let formats = matches("%(?:lld|@|.)", in: key)
        precondition(matches("%(?:lld|@|.)", in: value) == formats, "Format mismatch: \(language) \(key)")
        if formats == ["%@", "%@", "%@"] {
            let sample = String(format: value, "ce65e05da91b", "820 MB", "2 GB")
            precondition(["ce65e05da91b", "820 MB", "2 GB", "/root/MinisDev", ".deb"].allSatisfy { sample.contains($0) })
        } else if formats == ["%lld"] {
            precondition(String(format: value, Int64(423673169)).contains("423673169"))
        }
        if key.hasPrefix("Installs only to Linux") {
            precondition(["SHA-256", "SDK", "MinisDevOfflineKit.tar.gz", "/root/MinisDev", ".deb", "RootFS"].allSatisfy { value.contains($0) })
        }
        if key.hasPrefix("Imports environment.zip") {
            precondition(["SHA-256", "SDK", "MinisDevOfflineKit.tar.gz", "/root/MinisDev", "RootFS"].allSatisfy { value.contains($0) })
            let privacyWarning: String
            switch language {
            case "zh-Hans": privacyWarning = "请勿公开上传"
            case "zh-Hant": privacyWarning = "請勿公開上傳"
            default: privacyWarning = "do not upload it publicly"
            }
            precondition(value.localizedCaseInsensitiveContains(privacyWarning), "SDK privacy warning must remain: \(language)")
        }
    }
}
print("PASS MinisDev: \(keys.count) localized keys in English, Simplified Chinese and Traditional Chinese")
