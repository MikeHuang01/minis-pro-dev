#!/usr/bin/env swift
// R15 UI fixes from the R13 device screenshots:
//  - Search API Settings froze when tapped (NavigationLink destination in a Form).
//  - Token Usage sheet's Agent Loop section lacked the compaction count.
//  - RootFS management duplicated the Container Network (DNS) control, which
//    now lives only in Settings > Network > Shell Container DNS, and showed a
//    green "Rootfs installed successfully" row after installing.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

// MARK: 1. Search API Settings freeze

let tools = readIOS("Views/Settings/ToolsSettingsView.swift")
check("Search API Settings no longer uses NavigationLink inside the Form",
      !tools.contains("NavigationLink {\n                    WebSearchSettingsView()")
      && !tools.contains("NavigationLink {\n                    WebSearchSettingsView()"))
check("Search API Settings row is a Button opening a lazy sheet and resyncs availability on dismiss",
      tools.contains("@State private var showWebSearchSettings = false")
      && tools.contains("showWebSearchSettings = true")
      && tools.contains(".sheet(isPresented: $showWebSearchSettings, onDismiss: refreshWebSearchSourceStatus)")
      && tools.contains("CompatNavigationStack {\n                WebSearchSettingsView(onSourceChange: refreshWebSearchSourceStatus)"))
check("WebSearchSettingsView receives a Done toolbar button",
      tools.contains("struct WebSearchSettingsView: View {")
      && tools.contains("@Environment(\\.presentationMode) private var presentationMode")
      && tools.contains("ToolbarItem(placement: .compatTopBarTrailing)")
      && tools.contains("presentationMode.wrappedValue.dismiss()"))
check("WebSearchSettingsView snapshots groups/instances and adapter state on appear",
      tools.contains("@State private var groups: [ModelGroup] = []")
      && tools.contains("@State private var instances: [ProviderInstance] = []")
      && tools.contains("@State private var nativeAdapterAvailable = false")
      && tools.contains("ForEach(instances) { instance in")
      && tools.contains("ForEach(webSearchGroups) { group in Text(group.name).tag(group.id) }")
      && tools.contains("groups = store.config.modelGroups")
      && tools.contains("instances = store.config.instances")
      && tools.contains("nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable"))
check("WebSearchSettingsView body no longer reads ProviderConfigStore.shared or Keychain via computed adapter",
      !tools.contains("ForEach(ProviderConfigStore.shared.config.modelGroups)")
      && !tools.contains("ForEach(ProviderConfigStore.shared.config.instances)")
      && !tools.contains("private var nativeAdapterAvailable: Bool"))

// MARK: 2. Token Usage sheet: compaction count

let tokenSheet = readIOS("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")
check("Token Usage Agent Loop section keeps Estimated interactions",
      tokenSheet.contains("StatRow(label: LKey(\"Estimated interactions\"), value: \"\\(s.loopCount)\", icon: \"repeat\")"))
check("Token Usage Agent Loop section shows Compactions from the session counter",
      tokenSheet.contains("StatRow(label: LKey(\"Compactions\"), value: \"\\(vm.sessionCompactionCount)\"")
      && tokenSheet.contains("icon: \"arrow.down.right.and.arrow.up.left\")")
      && tokenSheet.contains("Section(header: Text(LKey(\"Agent Loop\")))"))

let catalogData = (try? Data(contentsOf: ios.appendingPathComponent("Localizable.xcstrings"))) ?? Data()
let catalogRoot = (try? JSONSerialization.jsonObject(with: catalogData)) as? [String: Any]
let catalog = catalogRoot?["strings"] as? [String: Any]
let compactionEntry = catalog?["Compactions"] as? [String: Any]
let compactionLocs = compactionEntry?["localizations"] as? [String: Any]
func loc(_ lang: String) -> String {
    (((compactionLocs?[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
}
check("Compactions localization exists in en / zh-Hans / zh-Hant",
      loc("en") == "Compactions" && loc("zh-Hans") == "压缩次数" && loc("zh-Hant") == "壓縮次數")

// MARK: 3. RootFS management: drop duplicate Container Network + install success row

let rootfs = readIOS("Views/Rootfs/RootfsManagementView.swift")
check("RootFS management no longer embeds ContainerNetworkSection()",
      !rootfs.contains("ContainerNetworkSection()"))
check("shared ContainerNetworkSection is still defined for the Shell DNS page",
      rootfs.contains("struct ContainerNetworkSection: View"))
let shellDns = readIOS("Views/Rootfs/ContainerDnsSettingsView.swift")
check("Shell Container DNS keeps the shared Container Network section",
      shellDns.contains("ContainerNetworkSection()"))
check("RootFS install success no longer sets a green resultMessage",
      !rootfs.contains("self.resultMessage = \"✅ \" + AppLocalized(\"Rootfs installed successfully\")")
      && rootfs.contains("self.resultMessage = nil\n                    self.refresh()"))
check("Queued maintenance install also suppresses the green success row",
      rootfs.contains("var quietInstall = false")
      && rootfs.contains("suppressInstallBanner")
      && rootfs.contains("if suppressInstallBanner {")
      && rootfs.contains("self.resultMessage = \"✅ \" + message"))
check("RootFS install/reset error rows still render",
      rootfs.contains("self.resultMessage = \"❌ \" + String(format: AppLocalized(\"Installation failed: %@\"), error.localizedDescription)")
      && rootfs.contains("self.resultMessage = \"❌ \" + error.localizedDescription"))
check("RootFS install still reports success through state refresh",
      rootfs.contains("self.lastOperationSuccess = true\n                    // [T-r15-no-install-banner]")
      && rootfs.contains("self.refresh()"))
let ishTest = readIOS("MinisTests/Standalone/ISHContainerNetworkDnsTests.swift")
check("ISH container DNS regression test expects the RootFS page to drop the duplicate",
      ishTest.contains("!view.contains(\"ContainerNetworkSection()\")")
      && ishTest.contains("shellDns.contains(\"ContainerNetworkSection()\")"))

// MARK: 4. Workflow wiring for R15 standalone tests

let root = ios.deletingLastPathComponent().deletingLastPathComponent()
let workflow = (try? String(contentsOf: root.appendingPathComponent(".github/workflows/r18-build.yml"), encoding: .utf8)) ?? ""
let runner = (try? String(contentsOf: root.appendingPathComponent("scripts/r17_run_standalone_tests.sh"), encoding: .utf8)) ?? ""
check("build workflow invokes the standalone regression gate", workflow.contains("scripts/r17_run_standalone_tests.sh"))
for test in ["R15EvidenceFixTests", "R15BackgroundRetryTests", "R15HistorySummaryTests", "R15UIFixesTests",
             "R15TelemetryAnimationTests", "R15SkillsFreezeTests"] {
    check("CI runs \(test)", runner.contains(test))
}

if failures > 0 {
    print("R15UIFixesTests FAILED (\(failures))")
    exit(1)
}
print("R15UIFixesTests passed")
