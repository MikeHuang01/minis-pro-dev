# -*- coding: utf-8 -*-
"""R9 integrated source contract checks.

Windows has no Swift compiler. These checks pin the exact R9 fixes (lazy
navigation sheets, bounded sidebar rendering, About layout and single-row
telemetry) and the localization entries; the macOS CI run remains the compile
and executable-test authority.
"""
import json
import os
import re
import sys

sys.stdout.reconfigure(encoding="utf-8")

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
IOS = os.path.join(ROOT, "src", "ios")
failures = 0


def check(label, ok):
    global failures
    print(("PASS " if ok else "FAIL ") + label)
    if not ok:
        failures += 1


def read(rel):
    return open(os.path.join(IOS, rel.replace("/", os.sep)), encoding="utf-8").read()


def code(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return "\n".join(re.sub(r"//.*$", "", line) for line in text.split("\n"))


def between(text, start, end):
    a = text.find(start)
    b = text.find(end, a + len(start)) if a >= 0 else -1
    return text[a:b] if a >= 0 and b >= 0 else ""


print("== runtime environment: destinations are built only by the lazy sheet ==")
tools = code(read("Views/Settings/ToolsSettingsView.swift"))
tools_view = between(tools, "struct ToolsSettingsView: View {", "enum RuntimeEnvironmentDestination:")
route = between(tools, "struct RuntimeEnvironmentSheet: View {", "extension AIChatViewModel {")
market = code(read("Views/ContentView/Sheets/MarketplaceView.swift"))
git = code(read("Views/ContentView/Sheets/GitWorkspaceView.swift"))
packages = code(read("Views/ContentView/Sheets/DevicePackagesView.swift"))
for name in ["DeviceShellConsoleView()", "DeviceStatusView()", "MarketplaceView()",
             "GitWorkspaceView(embedsNavigation: false)", "DevicePackagesView(embedsInNavigation: false)",
             "FileBrowserView.deviceRoot(showsCloseButton: false)", "SystemChangesView()"]:
    check("route sheet constructs " + name, name in route)
    check("Tools view does not construct " + name, name not in tools_view)
check("runtime rows are Buttons that set a lightweight route state",
      "runtimeDestinationRow(.terminal" in tools_view and "runtimeDestination = destination" in tools_view
      and ".sheet(item: $runtimeDestination)" in tools_view)
check("File Browser can hide its own Close when hosted by the Done sheet",
      "showsCloseButton: Bool = true" in code(read("Views/Rootfs/FileBrowserView.swift"))
      and "if showsCloseButton" in code(read("Views/Rootfs/FileBrowserView.swift")))
market_header = between(market, "struct MarketplaceView: View {", "var body: some View {")
check("Marketplace stored properties no longer initialize MCPStore/SkillStore",
      "MCPStore.shared" not in market_header and "SkillStore.shared" not in market_header
      and "@StateObject private var stores = MarketplaceStoreObserver()" in market_header)
check("Marketplace attaches stores only in onAppear",
      "stores.loadMCP()" in market and "stores.loadSkills()" in market)
check("Git and package rows no longer use eager NavigationLink(destination:)",
      "NavigationLink(destination:" not in git and "NavigationLink(destination:" not in packages)
check("GitRepositoryModel does not probe Rootfs during init",
      "@Published var gitInstalled = false" in git
      and "gitInstalled = GitWorkspaceDisk.isGitInstalled" in between(git, "func refresh() {", "nonisolated static func parseStatus"))

print()
print("== sidebar: bounded list, no per-pass 4.7k key allocation, no body @State write ==")
content = code(read("Views/ContentView/ContentView.swift"))
grouping = code(read("Views/ContentView/ContentView+SidebarGrouping.swift"))
session_list = code(read("Views/ContentView/ContentView+SessionList.swift"))
groups = code(read("Views/ContentView/Sidebar/SidebarGroups.swift"))
check("ordinary sidebar has a bounded 100-row render window",
      "static let sidebarSessionPageSize = 100" in content
      and "@State var sidebarVisibleSessionLimit = Self.sidebarSessionPageSize" in content
      and "sidebarRenderWindow(sidebarGroupsMemo.groups)" in grouping
      and "output[i].ids = Array(all.prefix(shown))" in grouping)
check("Show more exposes the rest in both list layouts",
      session_list.count("sidebarShowMoreRow(group.hiddenSidebarCount)") == 2
      and "sidebarVisibleSessionLimit += Self.sidebarSessionPageSize" in session_list)
check("search/selection bypass the global window; data stays whole",
      "guard !searchResultsActive, !isSelecting else { return fullGroups }" in grouping
      and "sidebarVisibleSessionLimit" in grouping)
check("memo key uses a retained snapshot revision instead of mapping 4.7k keys per pass",
      "let sessions: SidebarSessionListRevision" in groups
      and "sessionListRevision(for: sessions)" in grouping
      and "SidebarGroupsMemoKey(" in grouping and "sessions: list.map" not in grouping
      and "retainedSessions = sessions" in groups and "invalidateSessionList()" in content)
check("no @State mutation is scheduled from the List body",
      "@State private var runningSessionIds" not in content
      and "DispatchQueue.main.async { runningSessionIds = ids }" not in content
      and "sidebarGroupsMemo.runningSessionIds = activeIds" in grouping
      and "sidebarGroupsMemo.runningSessionIds.contains(id)" in content)

print()
print("== background: lightweight entry + deferred first-frame work ==")
offload = code(read("Views/Settings/OffloadPermissionSettingsView.swift"))
background = code(read("Views/Settings/EnhancedBackgroundSettingsView.swift"))
check("Background row is a Button opening an independent sheet",
      "isBackgroundSheetPresented = true" in offload
      and ".sheet(isPresented: $isBackgroundSheetPresented)" in offload
      and "CompatNavigationStack {" in offload
      and offload.count("EnhancedBackgroundSettingsView()") == 1
      and "NavigationLink {" not in offload and "NavigationLink(" not in offload)
check("AVSpeechSynthesizer is created lazily by Preview, not by the page init",
      "private var synthesizer: AVSpeechSynthesizer?" in background
      and "func makeSynthesizer() -> AVSpeechSynthesizer" in background
      and "override init()" not in background
      and background.count("AVSpeechSynthesizer()") == 1)
on_appear = between(background, ".onAppear {", "@ViewBuilder\n    private func voicePicker")
check("location and catalog refresh are deferred off the synchronous onAppear path",
      "Task { @MainActor in" in on_appear
      and on_appear.find("keepAlive.refreshLocationAuthStatus()") > on_appear.find("Task { @MainActor in")
      and on_appear.find("voiceCatalog.prefetchIfNeeded()") > on_appear.find("Task { @MainActor in"))
check("first frame gates the 100+ voice Picker rows and shows a spinner for location",
      "firstFrameDone" in background and "didRefreshLocationStatus" in background
      and "if voiceCatalog.isReadyForCurrentLanguage, firstFrameDone" in background)

print()
print("== backup: destination detail is an independent sheet; hidden tab does not mount ==")
backup = code(read("Views/Settings/BackupSettingsView.swift"))
backup_dest = between(backup, "private var destinationSection: some View {",
                      "private func destinationBinding(for folder:")
backup_restore = code(read("Views/Settings/BackupAndRestoreView.swift"))
detail = code(read("Views/Settings/BackupDestinationDetailView.swift"))
detail_struct = between(detail, "struct BackupDestinationDetailView: View {",
                        "struct RcloneFolderBrowser: View {")
check("Backup destination rows capture the tapped value into Button state",
      "destinationDetail = .remote(r)" in backup_dest
      and "destinationDetail = .folder(folder)" in backup_dest
      and ".buttonStyle(.plain)" in backup_dest
      and "NavigationLink" not in backup_dest)
check("detail views are constructed only inside sheet content, with Done",
      backup.count(".sheet(item: $destinationDetail) { detail in") == 1
      and backup.count("BackupDestinationDetailView(target: .remote(r))") == 1
      and backup.count("BackupDestinationDetailView(target: .folder(folder))") == 1
      and "BackupDestinationDetailView" not in backup_dest
      and backup.count('Button(AppLocalized("Done")) { destinationDetail = nil }') == 2)
check("only the initially selected backup tab is mounted",
      "@State private var activatedTabs: Set<Tab>" in backup_restore
      and "_activatedTabs = State(initialValue: Set([initialTab]))" in backup_restore
      and "if activatedTabs.contains(.backup) {" in backup_restore
      and "if activatedTabs.contains(.restore) {" in backup_restore
      and "activatedTabs.insert(next)" in backup_restore)
check("detail scans once from the root after first paint, never in body/onAppear",
      detail_struct.count(".compatTask(id: scanKey) { await loadInitialPackages() }") == 1
      and "await Task.yield()" in detail_struct
      and "@State private var isLoadingPackages = true" in detail_struct
      and "@State private var isLoadingFolderPackages = true" in detail_struct
      and ".onAppear" not in detail_struct)

print()
print("== About: official centered layout ==")
about = code(read("Views/Settings/AboutView.swift"))
check("About is centered with the official Minis title",
      'Text(AppLocalized("Minis"))' in about
      and ".frame(maxWidth: .infinity, alignment: .center)" in about)
check("About shows localized Version/Built/Channel/environment and official description",
      'AppLocalized("Version %@")' in about and 'AppLocalized("Built %@")' in about
      and 'AppLocalized("Channel: %@")' in about and "Text(environmentLine)" in about
      and "Minis is your fully local, fully private on-device Agent." in about)
check("About reports a truthful channel",
      "appStoreReceiptURL" in about and "deviceEnvironment.info.isTrollStore" in about
      and "App Store" in about and "TrollStore" in about and "SideLoad" in about)
check("About restores the requested MikeHuang01 credit and keeps the official tagline",
      'Text(AppLocalized("Modified by MikeHuang01"))' in about
      and "Minis Pro is Your Fully Local" not in about
      and "SettingsRowIcon(symbol: \"link\", color: .blue)" in about
      and "SettingsRowIcon(symbol: \"exclamationmark\", color: .blue)" in about)

print()
print("== telemetry: one compact row, full VoiceOver sentence retained ==")
bar = code(read("Views/Chat/AIChatView/Composer/SessionTelemetryBar.swift"))
check("telemetry has no ViewThatFits or stacked/VStack fallback",
      "ViewThatFits" not in bar and "stackedDashboard" not in bar and "VStack" not in bar)
check("telemetry dashboard is one HStack of compact symbol+value segments",
      "HStack(spacing: 3)" in bar and "ForEach(segments)" in bar
      and "struct Segment: Identifiable" in bar
      and "Image(systemName: CompatSymbol.resolve(segment.symbol))" in bar
      and "Text(verbatim: segment.value)" in bar
      and ".lineLimit(1)" in bar and ".minimumScaleFactor(0.7)" in bar)
check("five optional segments remain in order and First Token stays optional",
      '"tokens"' in bar and '"cache"' in bar and '"context"' in bar
      and '"output"' in bar and '"firstToken"' in bar
      and "if let hit = telemetry.cacheHitPercent" in bar
      and "if let context = telemetry.context" in bar
      and "if let speed = telemetry.outputTokensPerSecond" in bar
      and "if let firstToken = telemetry.firstTokenLatency" in bar)
check("VoiceOver keeps the full localized sentence",
      '"%@ tokens"' in bar and '"cache hit %@"' in bar and '"context %@ used"' in bar
      and '"Output %@ tok/s"' in bar and '"First token %@"' in bar
      and ".accessibilityHidden(true)" in bar)

print()
print("== localization catalog ==")
catalog = json.load(open(os.path.join(IOS, "Localizable.xcstrings"), encoding="utf-8"))["strings"]
new_keys = {
    "Channel: %@": ("渠道：%@", "頻道：%@"),
    "Minis is your fully local, fully private on-device Agent.": (
        "Minis 是您完全本地、完全私密的设备端 Agent。",
        "Minis 是您完全本機、完全私密的裝置端 Agent。"),
    "App Store": ("App Store", "App Store"),
    "TrollStore": ("TrollStore", "TrollStore"),
    "SideLoad": ("侧载", "側載"),
}
for key, (hans, hant) in new_keys.items():
    entry = catalog.get(key, {}).get("localizations", {})
    en = entry.get("en", {}).get("stringUnit", {})
    zh = entry.get("zh-Hans", {}).get("stringUnit", {})
    zh2 = entry.get("zh-Hant", {}).get("stringUnit", {})
    ok = (en.get("state") == "translated" and en.get("value") == key
          and zh.get("state") == "translated" and zh.get("value") == hans
          and zh2.get("state") == "translated" and zh2.get("value") == hant)
    check("three-locale key: " + key[:70], ok)

workflow = open(os.path.join(ROOT, ".github", "workflows", "r17-build.yml"), encoding="utf-8").read()
standalone_runner = open(os.path.join(ROOT, "scripts", "r17_run_standalone_tests.sh"), encoding="utf-8").read()
check("build workflow invokes R17 standalone regression gate", "scripts/r17_run_standalone_tests.sh" in workflow)
for name in ["R9RuntimeEnvironment", "R9SidebarPerf", "R9BackgroundEntry",
             "R9BackupNavigation", "R9TelemetrySingleRow"]:
    check("workflow runs " + name + "Tests", name in standalone_runner)

print()
if failures:
    print(f"{failures} FAILURE(S)")
    sys.exit(1)
print("ALL R9 STATIC CHECKS PASSED")
