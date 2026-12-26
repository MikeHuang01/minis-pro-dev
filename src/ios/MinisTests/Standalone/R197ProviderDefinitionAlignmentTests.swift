import Foundation

/// Source-contract checks for the R19.7 provider-definition settings page.
/// Run with: swift src/ios/MinisTests/Standalone/R197ProviderDefinitionAlignmentTests.swift
@main
struct R197ProviderDefinitionAlignmentTests {
    static func main() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let ios = root
        let definitionPath = ios.appendingPathComponent("Views/Providers/ProviderDefinitionViews.swift")
        let providersPath = ios.appendingPathComponent("Views/Providers/ProviderInstancesView.swift")
        let catalogPath = ios.appendingPathComponent("Localizable.xcstrings")
        let definition = try String(contentsOf: definitionPath, encoding: .utf8)
        let providers = try String(contentsOf: providersPath, encoding: .utf8)
        let catalogData = try Data(contentsOf: catalogPath)
        let catalog = try JSONSerialization.jsonObject(with: catalogData) as! [String: Any]
        let strings = catalog["strings"] as! [String: [String: Any]]
        var failures: [String] = []

        func check(_ name: String, _ condition: @autoclosure () -> Bool) {
            if condition() { print("PASS \(name)") }
            else { failures.append(name); print("FAIL \(name)") }
        }

        let toggle = definition.range(of: "Toggle(AppLocalized(\"Use AI Provider Definition Files\")")?.lowerBound
        let installed = definition.range(of: "AppLocalized(\"No definition files installed\")")?.lowerBound
        let add = definition.range(of: "Section(header: Text(AppLocalized(\"Add\")))")?.lowerBound
        let clear = definition.range(of: "AppLocalized(\"Clear All Logs and Traces\")")?.lowerBound
        check("definition page order is toggle → installed → add → clear", {
            guard let toggle, let installed, let add, let clear else { return false }
            return toggle < installed && installed < add && add < clear
        }())
        check("empty installed state uses Bot wording", definition.contains("No definition files installed"))
        let addTexts = ["Import file", "https://example.com/provider.js", "Import from URL", "Paste from Clipboard", "Start from Template"]
        check("add area contains all four import paths", addTexts.allSatisfy { definition.contains($0) })
        check("risk notice lives in add-section footer", definition.contains("Definition files run their own code") && definition.contains("} footer: {"))
        check("inline log history was removed", !definition.contains("ForEach(visibleEntries)") && !definition.contains("visibleEntryLimit"))
        check("Bot configuration editor remains available", definition.contains("ProviderDefinitionBotView(definition: definition)"))
        check("provider list entry reads persisted enable flag", providers.contains("@AppStorage(\"modelProviderDefinitions.enabled\")") && providers.contains("providerDefinitionsEnabled ? AppLocalized(\"On\") : AppLocalized(\"Off\")"))

        let requiredKeys = [
            "Use AI Provider Definition Files", "Installed", "No definition files installed", "Add",
            "Import file", "Import from URL", "Paste from Clipboard", "Start from Template",
            "Clear All Logs and Traces", "Logs and traces must be enabled separately on each provider's own page.",
            "AI Provider Definition Files", "On", "Off", "Bot definition · %@ · Settings: %@",
        ]
        for key in requiredKeys {
            let locales = (strings[key]?["localizations"] as? [String: Any]) ?? [:]
            check("catalog covers en/zh-Hans/zh-Hant: \(key)", ["en", "zh-Hans", "zh-Hant"].allSatisfy { locales[$0] != nil })
        }

        if !failures.isEmpty {
            print("R197ProviderDefinitionAlignmentTests failed: \(failures.count)")
            exit(1)
        }
        print("R197ProviderDefinitionAlignmentTests passed")
    }
}
