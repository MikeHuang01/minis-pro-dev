#!/usr/bin/env swift
// [T-skill-settings-navigation-invariant] Root settings rows must use one
// typed-path Button action rather than closure NavigationLinks. This pins the
// route contract, pressed-only visual state and Settings-scoped animation
// suppression. Animated UIKit/SwiftUI behavior still needs a device.
//
// Run: swift SkillSettingsNavigationInvariantTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relativePath: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
}
func section(_ text: String, from start: String, to end: String) -> String? {
    guard let startRange = text.range(of: start),
          let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else { return nil }
    return String(text[startRange.lowerBound..<endRange.lowerBound])
}
var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "PASS \(label)" : "FAIL \(label)")
    if !condition { failures += 1 }
}

let settings = source("Views/Settings/SettingsSheet.swift")
let skills = source("Views/Skills/SkillsManagementView.swift")
let compatUI = source("Shared/Compat14/Compat14UI.swift")

print("[1] Shared typed-path root row contract")
let agentSection = section(settings, from: "private var agentSection: AnyView {", to: "private var storageSection: AnyView {") ?? ""
let rootSections = [
    section(settings, from: "private var providersSection: AnyView {", to: "private var appearanceSection: AnyView {") ?? "",
    section(settings, from: "private var appearanceSection: AnyView {", to: "private var agentSection: AnyView {") ?? "",
    agentSection,
    section(settings, from: "private var storageSection: AnyView {", to: "private var permissionsSection: AnyView {") ?? "",
    section(settings, from: "private var permissionsSection: AnyView {", to: "private var logsSection: AnyView {") ?? "",
    section(settings, from: "private var logsSection: AnyView {", to: "private var aboutSection: AnyView {") ?? "",
    section(settings, from: "private var aboutSection: AnyView {", to: "private func applyPendingDeepLink() {") ?? "",
].joined(separator: "\n")
let stableAgentIDs = [
    "settings.agent.tools", "settings.agent.subagents", "settings.agent.skills",
    "settings.agent.soul", "settings.agent.memory", "settings.agent.contextManagement", "settings.agent.mcp",
    "settings.agent.environmentVariables", "settings.agent.enhancedBackground",
]
let idPositions = stableAgentIDs.compactMap { agentSection.range(of: "id: \"\($0)\"")?.lowerBound }
check("every Agent Runtime row has an explicit stable identity",
      stableAgentIDs.count == 9 && idPositions.count == stableAgentIDs.count)
check("Agent Runtime identities follow the visual row order",
      idPositions.elementsEqual(idPositions.sorted { $0 < $1 }))
check("root settings sections route through the shared row helper (no inline NavigationLink or LazyDestination)",
      !rootSections.contains("NavigationLink {") && !rootSections.contains("LazyDestination"))
let rootRouteNames = [
    "providers", "modelGroups", "usage", "appearance", "tools", "subAgents",
    "skills", "soul", "memory", "contextManagement", "mcpIntegrations", "environments", "background",
    "storage", "sharedFolders", "mountedFolders", "cloudSync", "backupAndRestore",
    "permissions", "faceIDProtection", "logs", "about",
]
let rootRowsHaveRoutes = rootRouteNames.allSatisfy {
    rootSections.contains("settingsNavigationRow(.\($0),")
}
check("each visible root destination is exposed by the shared typed-path row helper",
      rootRouteNames.count == 22 && rootRowsHaveRoutes)
let destinationSwitch = section(settings,
                                from: "fileprivate func settingsDestination(_ dest: SettingsDestination)",
                                to: "private func pushSettings(_ destination: SettingsDestination)") ?? ""
let eachRootRouteHasDestination = rootRouteNames.allSatisfy {
    destinationSwitch.contains("case .\($0):")
}
check("each root path value still resolves to a destination view",
      eachRootRouteHasDestination)
let rootRowIDs = [
    "settings.providers", "settings.modelGroups", "settings.usage", "settings.appearance",
    "settings.agent.tools", "settings.agent.subagents", "settings.agent.skills", "settings.agent.soul",
    "settings.agent.memory", "settings.agent.contextManagement", "settings.agent.mcp", "settings.agent.environmentVariables",
    "settings.agent.enhancedBackground", "settings.storage", "settings.sharedFolders",
    "settings.mountedFolders", "settings.cloudSync", "settings.backupAndRestore",
    "settings.permissions", "settings.faceIDProtection", "settings.logs", "settings.about",
]
let rootIDsAreStableAndDistinct = rootRowIDs.allSatisfy { rootSections.contains("id: \"\($0)\"") }
    && Set(rootRowIDs).count == rootRowIDs.count
check("all root rows retain distinct stable identities", rootIDsAreStableAndDistinct)
let skillsID = agentSection.range(of: "id: \"settings.agent.skills\"")
let addedBackgroundID = agentSection.range(of: "id: \"settings.agent.enhancedBackground\"")
check("the new Background row follows Skills, preserving existing row positions",
      skillsID != nil && addedBackgroundID != nil && skillsID!.lowerBound < addedBackgroundID!.lowerBound)

print("\n[2] Path append, highlight and disclosure invariants")
let sharedRow = section(settings, from: "private func settingsNavigationRow<Label: View>(", to: "private var providersSection: AnyView {") ?? ""
let appendAction = section(settings, from: "private func appendSettingsDestination(", to: "private func resetSettingsPath()") ?? ""
check("R19.6 iOS16 crash fix: shared row is a value-driven NavigationLink with a full-width target and stable accessibility id",
      sharedRow.contains("NavigationLink(value: destination)")
      && !sharedRow.contains("settingsDestination(destination)")
      && sharedRow.contains(".frame(maxWidth: .infinity, alignment: .leading)")
      && sharedRow.contains(".contentShape(Rectangle())")
      && sharedRow.contains(".accessibilityIdentifier(id)"))
check("R19.7 iOS16 crash fix: typed route values survive while Compat14PathStack erases its view builders",
      settings.contains("@State private var navPath: [SettingsDestination] = []")
      && settings.contains("Compat14PathStack(path: $navPath) {")
      && !settings.contains("NavigationPath()")
      && !settings.contains("NavigationLink {\n            settingsDestination(destination)")
      && compatUI.contains("struct Compat14PathStack<Element: Hashable>: View")
      && compatUI.contains("private let content: () -> AnyView")
      && compatUI.contains("private let destination: (Element) -> AnyView")
      && compatUI.contains("self.destination = { AnyView(destination($0)) }"))
let destinationReturn = section(settings,
                                from: "fileprivate func settingsDestination(_ dest: SettingsDestination)",
                                to: "private func pushSettings(_ destination: SettingsDestination)") ?? ""
check("R19.7 iOS16 crash fix: every large settings builder returns AnyView at a small boundary",
      destinationReturn.contains("-> AnyView {")
      && !destinationReturn.contains("-> some View")
      && settings.contains("private func settingsPage<Page: View>(_ page: Page) -> AnyView")
      && settings.contains("AnyView(page.settingsNavigationResponse())")
      && sharedRow.contains(") -> AnyView {")
      && sharedRow.contains("AnyView(NavigationLink(value: destination) {")
      && settings.contains("private var aboutFeedbackRow: AnyView")
      && settings.contains("let button = AnyView(")
      && settings.contains("let decoratedRoot = AnyView(root)")
      && settings.components(separatedBy: "Section: AnyView {").count - 1 == 8
      && settings.contains("AnyView(Section(header: Text(\"About\")) {"))
check("R19.6 the definitions manager is a SettingsDestination value route and every pushed page reports its response",
      settings.contains("case providerDefinitions")
      && destinationSwitch.contains("case .providerDefinitions:\n            return settingsPage(ProviderDefinitionViews())")
      && settings.contains(".settingsNavigationResponse()"))
check("all Settings path appends are centralized through a disabled-animation transaction",
      appendAction.contains("Transaction(animation: nil)")
      && appendAction.contains("transaction.disablesAnimations = true")
      && appendAction.contains("withTransaction(transaction)")
      && appendAction.contains("navPath.append(destination)"))
let directPathAppends = settings.components(separatedBy: "navPath.append(").count - 1
let pendingRoute = section(settings,
                            from: "private func applyPendingDeepLink() {",
                            to: "fileprivate static func makeFeedbackEmailURL()") ?? ""
check("deep links use the same centralized append/reset path contract",
      directPathAppends == 1 && pendingRoute.contains("resetSettingsPath()")
      && !pendingRoute.contains("navPath.append("))
check("native NavigationLink supplies the disclosure indicator, without a duplicate manual chevron",
      !sharedRow.contains("Image(systemName: \"chevron.right\")"))
check("root rows use native press feedback with no custom state or layout mutation",
      !sharedRow.contains("configuration.isPressed")
      && !sharedRow.contains("settingsRowPress")
      && !sharedRow.contains("heldSettingsRowID")
      && !sharedRow.contains("scaleEffect")
      && !sharedRow.contains("offset("))
check("root rows leave the grouped card to UIKit when idle; no second pulse for late pushes",
      !sharedRow.contains(".listRowBackground(")
      && sharedRow.contains(".modifier(SettingsTransitionFill(selected: navPath.first == destination, isLink: true))")
      && settings.components(separatedBy: ".listRowBackground(").count == 2
      && settings.contains(".listRowBackground(phase != .idle && isEnabled ? PressFeedback.rowFill(colorScheme) : nil)")
      && settings.contains("else if !isLink || phase != .idle { setPhase(.pushing) }")
      && !settings.contains("SettingsRowPressTracker")
      && !settings.contains("heldSettingsRowID"))
let settingsBody = section(settings, from: "var body: some View {", to: "/// A pushed page answers the row tap") ?? ""
check("Settings root keeps low-frequency body-build and first-appearance timing markers",
      settingsBody.contains("[SettingsSheet] body build took")
      && settingsBody.contains("initToAppear=")
      && settingsBody.contains("bodyToAppear="))
check("root navigation is owned by native NavigationLink and never delayed by a manual asyncAfter push",
      !settings.contains("DispatchQueue.main.asyncAfter")
      && !settings.contains("pendingRouteStartedAt"))

print("\n[3] Normal and deep-link routes still reach the same Skills page")
let skillRow = section(agentSection,
                       from: "settingsNavigationRow(.skills, id: \"settings.agent.skills\") {",
                       to: "// [T-skill-settings-row-identity]") ?? ""
let destination = section(settings,
                           from: "fileprivate func settingsDestination(_ dest: SettingsDestination)",
                           to: "private func pushSettings(_ destination: SettingsDestination)") ?? ""
check("the visible Skills row keeps its label/icon and uses the stable identity",
      skillRow.contains("Text(\"Skills\")")
      && skillRow.contains("SettingsRowIcon(symbol: \"puzzlepiece.extension\"")
      && agentSection.contains("id: \"settings.agent.skills\""))
check("the .skills Settings destination builds SkillsManagementView",
      destination.contains("case .skills:\n            return settingsPage(SkillsManagementView { skillId in")
      && destination.contains("pushSettings(.skillDetail(id: skillId))"))
check("skill detail is a route in the same Settings navigation host",
      destination.contains("case .skillDetail(let skillId):\n            return settingsPage(SkillDetailView(skillId: skillId)")
      && destination.contains("withTransaction(transaction) { navPath.removeLast() }"))
check("a Skills deep link appends SettingsDestination.skills",
      pendingRoute.contains("case .skills:\n            appendSettingsDestination(.skills)"))

print("\n[4] Skills List and searchable navigation geometry")
let skillsRoot = section(skills, from: "struct SkillsManagementView: View {", to: "private func forceSyncAllSkills()") ?? ""
check("the Settings destination uses a native inset-grouped List",
      skillsRoot.contains("        List {") && skillsRoot.contains(".compatInsetGroupedList()"))
check("search remains in the navigation-bar drawer",
      skillsRoot.contains(".navigationTitle(LKey(\"Skills\"))")
      && skillsRoot.contains(".compatSearchable(text: $searchQuery, placement: .navigationBarDrawer(displayMode: .always)"))
let titlePosition = skillsRoot.range(of: ".navigationTitle(LKey(\"Skills\"))")?.lowerBound
let inlineModePosition = skillsRoot.range(of: ".navigationBarTitleDisplayMode(.inline)")?.lowerBound
let searchablePosition = skillsRoot.range(of: ".compatSearchable(text: $searchQuery")?.lowerBound
check("Skills fixes the title bar to inline before searchable is attached",
      titlePosition != nil && inlineModePosition != nil && searchablePosition != nil
      && titlePosition! < inlineModePosition! && inlineModePosition! < searchablePosition!)
// [R17-freeze] The detail is pushed into the Settings host stack, not presented
// as a second modal from the Skills destination.
let skillsRootBody = section(skillsRoot, from: "    var body: some View {", to: ".sheet(isPresented: $showImportSheet)") ?? ""
check("the Settings Skills root List is not wrapped in another NavigationStack/View",
      !skillsRootBody.isEmpty
      && !skillsRootBody.contains("NavigationStack") && !skillsRootBody.contains("NavigationView")
      && !skillsRootBody.contains("CompatNavigationStack"))
check("the Skills detail no longer creates a nested sheet presenter",
      skillsRoot.contains("var onOpenSkill: ((String) -> Void)? = nil")
      && skillsRoot.contains("if let onOpenSkill { onOpenSkill(skill.id) }")
      && !skillsRoot.contains(".sheet(item: $selectedSkillForDetail"))
check("only explicit import/browser actions add presentations to Skills",
      skillsRoot.contains(".sheet(isPresented: $showImportSheet)")
       && skillsRoot.contains(".fullScreenCover(isPresented: $showSkillsBrowser, onDismiss: {"))

print("\n[5] File editor feedback-loop invariants")
let editor = source("Views/Skills/SkillFileEditorView.swift")
let fileRow = section(skills, from: "Section(header: Text(LKey(\"Files\"))) {", to: "if let updateError {") ?? ""
check("the Settings file row asks UIKit to present the whole file screen itself",
      fileRow.contains("Button {")
      && fileRow.contains("SkillFileEditorPresenter.present(skillId: skillId,")
      && !fileRow.contains("NavigationLink")
      && !fileRow.contains("SkillFileDetailView"))
check("no SwiftUI representable or SwiftUI text state remains around the file screen",
      !editor.contains("UIViewControllerRepresentable")
      && !editor.contains("struct SkillFileEditorView")
      && !fileRow.contains("@State") && !fileRow.contains("@ObservedObject")
      && !fileRow.contains("@Binding")
      && !fileRow.contains("TextEditor(text: $content)")
      && !fileRow.contains(".onChange(of: content)"))
check("the file screen is a full-screen UIKit navigation controller with a bounded read-only preview",
      editor.contains("nav.modalPresentationStyle = .fullScreen")
      && editor.contains("UINavigationController(rootViewController: preview)")
      && editor.contains("SkillFilePaginator.paginate(loaded)")
      && editor.contains("static let pageCharBudget = 2000"))
check("the editor owns dirty state and Save enablement and suppresses programmatic callbacks",
      editor.contains("applyingProgrammaticText = true")
      && editor.contains("guard !applyingProgrammaticText else { return }")
      && editor.contains("saveButton.isHidden = !dirty")
      && editor.contains("saveButton.isEnabled = dirty && !isSaving"))
check("neither the presenter nor the editor creates a nested SwiftUI navigation stack",
      !editor.contains("NavigationStack") && !editor.contains("NavigationView"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
