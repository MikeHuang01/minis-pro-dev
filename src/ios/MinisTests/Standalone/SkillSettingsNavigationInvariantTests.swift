#!/usr/bin/env swift
// [T-skill-settings-navigation-invariant] Root settings rows must use one
// typed-path Button action rather than closure NavigationLinks. This pins the
// route contract, button-local feedback and silent restoration of deep links.
// Animated UIKit/SwiftUI behavior still needs a device.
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
    section(settings, from: "private var aboutSection: AnyView {", to: "private func applyPendingDeepLink(") ?? "",
].joined(separator: "\n")
let stableAgentIDs = [
    "settings.agent.tools", "settings.agent.subagents", "settings.agent.contextManagement",
    "settings.agent.skills", "settings.agent.soul", "settings.agent.memory", "settings.agent.mcp",
    "settings.agent.environmentVariables",
]
let idPositions = stableAgentIDs.compactMap { agentSection.range(of: "id: \"\($0)\"")?.lowerBound }
check("every Agent Runtime row has an explicit stable identity",
      stableAgentIDs.count == 8 && idPositions.count == stableAgentIDs.count)
check("Agent Runtime identities follow the visual row order",
      idPositions.elementsEqual(idPositions.sorted { $0 < $1 }))
check("the settings headers keep their intended case and context has a teal contraction icon",
      rootSections.contains("Text(AppLocalized(\"AI Providers\")).textCase(nil)")
      && agentSection.contains("Text(AppLocalized(\"Agent Runtime\")).textCase(nil)")
      && agentSection.contains("SettingsRowIcon(symbol: \"arrow.down.right.and.arrow.up.left\", size: 10.5, color: .teal)"))
check("root settings sections route through the shared row helper (no inline NavigationLink or LazyDestination)",
      !rootSections.contains("NavigationLink {") && !rootSections.contains("LazyDestination"))
let rootRouteNames = [
    "providers", "modelGroups", "usage", "appearance", "tools", "subAgents",
    "skills", "soul", "memory", "contextManagement", "mcpIntegrations", "environments",
    "storage", "sharedFolders", "mountedFolders", "cloudSync", "backupAndRestore",
    "permissions", "faceIDProtection", "logs", "about",
]
let rootRowsHaveRoutes = rootRouteNames.allSatisfy {
    rootSections.contains("settingsNavigationRow(.\($0),")
}
check("each visible root destination is exposed by the shared typed-path row helper",
      rootRouteNames.count == 21 && rootRowsHaveRoutes)
let destinationSwitch = section(settings,
                                from: "fileprivate func settingsDestination(_ dest: SettingsDestination)",
                                to: "private func pushSettings(_ destination: SettingsDestination)") ?? ""
let eachRootRouteHasDestination = rootRouteNames.allSatisfy {
    destinationSwitch.contains("case .\($0):")
}
check("each visible root path resolves and the deep-link-only Background route remains available",
      eachRootRouteHasDestination
      && destinationSwitch.contains("case .background:\n            return settingsPage(EnhancedBackgroundSettingsView())"))
let rootRowIDs = [
    "settings.providers", "settings.modelGroups", "settings.usage", "settings.appearance",
    "settings.agent.tools", "settings.agent.subagents", "settings.agent.skills", "settings.agent.soul",
    "settings.agent.memory", "settings.agent.contextManagement", "settings.agent.mcp", "settings.agent.environmentVariables",
    "settings.storage", "settings.sharedFolders",
    "settings.mountedFolders", "settings.cloudSync", "settings.backupAndRestore",
    "settings.permissions", "settings.faceIDProtection", "settings.logs", "settings.about",
]
let rootIDsAreStableAndDistinct = rootRowIDs.allSatisfy { rootSections.contains("id: \"\($0)\"") }
    && Set(rootRowIDs).count == rootRowIDs.count
check("all root rows retain distinct stable identities", rootIDsAreStableAndDistinct)
let skillsID = agentSection.range(of: "id: \"settings.agent.skills\"")
check("the Settings root does not duplicate Background; Permissions remains its visible entry",
      skillsID != nil && !agentSection.contains("settings.agent.enhancedBackground")
      && settings.contains("settingsNavigationRow(.permissions, id: \"settings.permissions\")"))

print("\n[2] Path append, highlight and disclosure invariants")
let sharedRow = section(settings, from: "private func settingsNavigationRow<Label: View>(", to: "private var providersSection: AnyView {") ?? ""
let appendAction = section(settings, from: "private func appendSettingsDestination(", to: "private func resetSettingsPath()") ?? ""
check("the shared root button passes only its typed destination and keeps a full-width target with a stable id",
      sharedRow.contains("SettingsActionButton {")
      && sharedRow.contains("pushSettings(destination)")
      && !sharedRow.contains("NavigationLink")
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
      && sharedRow.contains("let title = AnyView(label())")
      && sharedRow.contains("AnyView(SettingsActionButton {")
      && settings.contains("private var settingsList: AnyView {")
      && settings.contains("return AnyView(List {")
      && settings.contains("private var aboutFeedbackRow: AnyView")
      && settings.contains("let button = AnyView(")
      && settings.contains("let decoratedRoot = AnyView(root)")
      && settings.components(separatedBy: "Section: AnyView {").count - 1 == 8
      && settings.contains("AnyView(Section(header: Text(\"About\")) {"))
check("R19.6 the definitions manager is a SettingsDestination value route and every pushed page reports its response",
      settings.contains("case providerDefinitions")
      && destinationSwitch.contains("case .providerDefinitions:\n            return settingsPage(ProviderDefinitionViews())")
      && settings.contains(".settingsNavigationResponse()"))
check("the root push animates exactly once, while the default deep-link append remains nonanimated",
      settings.contains("pushTapped(destination, from: [], source: rootSource)")
      && settings.contains("if navPath == path {\n            appendSettingsDestination(destination, animated: true)")
      && appendAction.contains("animated: Bool = false")
      && appendAction.contains("Transaction(animation: animated ? .default : nil)")
      && appendAction.contains("transaction.disablesAnimations = !animated")
      && appendAction.contains("withTransaction(transaction)")
      && appendAction.contains("navPath.append(destination)"))
check("only a fresh tap on the verified top page may repair a mismatched path",
      settings.contains("elapsed >= 0.5, !hasPendingRoute")
      && settings.contains("route == path.last")
      && settings.contains("marker.isDescendant(of: page)")
      && settings.contains("top === nav.visibleViewController")
      && !settings.contains("viewControllers.count == path.count")
      && settings.contains("nav.transitionCoordinator == nil, top.transitionCoordinator == nil")
      && settings.contains("nav.presentedViewController == nil, top.presentedViewController == nil")
      && settings.contains("guard repair != .ignore else { return }")
      && settings.contains("if repair == .rebind {")
      && settings.contains("withAnimation { navPath = path + [destination] }")
      && settings.contains(".id(navigationGeneration)"))
let host = source("Views/ContentView/ContentView.swift")
check("only the outer presentation releases the guard, not a pushed page or a covered settings list",
      settings.components(separatedBy: "presentationInFlight = false").count == 3
      && settings.contains("static func endPresentation() {\n        presentationInFlight = false")
      && (section(host, from: ".sheet(item: $activeToolSheet, onDismiss: {", to: "toolSheetContent(sheet)") ?? "")
          .contains("SettingsSheet.endPresentation()"))
let directPathAppends = settings.components(separatedBy: "navPath.append(").count - 1
let rootBoundary = section(settings, from: "private struct RootListContent: View, Equatable {", to: "private var settingsList: AnyView {") ?? ""
check("path-only publishes do not eagerly construct the eight root sections or cache another sheet's actions",
      rootBoundary.contains("owner: ObjectIdentifier(rootSource)")
      && rootBoundary.contains("build: { settingsList }") && rootBoundary.contains(".equatable()")
      && rootBoundary.contains("lhs.owner == rhs.owner") && !rootBoundary.contains("navPath")
      && rootBoundary.contains("lhs.feedbackPresented == rhs.feedbackPresented")
      && rootBoundary.contains("lhs.biometricAvailable == rhs.biometricAvailable")
      && rootBoundary.contains("lhs.locale == rhs.locale")
      && rootBoundary.contains("lhs.appearance == rhs.appearance")
      && rootBoundary.contains("lhs.iconStyle == rhs.iconStyle")
      && rootBoundary.contains("publisher(for: SettingsIconStyle.didChange)")
      && settings.contains("Compat14PathStack(path: $navPath) {\n            rootListContent"))
let pendingRoute = section(settings,
                            from: "private func applyPendingDeepLink(",
                            to: "fileprivate static func makeFeedbackEmailURL()") ?? ""
check("deep links use the same centralized append/reset path contract",
      directPathAppends == 1 && pendingRoute.contains("resetSettingsPath()")
      && pendingRoute.contains("guard let target = deepLink.pendingSettingsTarget else { return }")
      && pendingRoute.contains("deepLink.pendingSettingsTarget = nil")
      && !pendingRoute.contains("navPath.append(")
      && settings.contains(".onReceive(DeepLinkCoordinator.shared.$pendingSettingsTarget.dropFirst()) { target in")
      && settings.contains("guard let target else { return }\n                DispatchQueue.main.async {\n                    guard deepLink.pendingSettingsTarget == target else { return }\n                    applyPendingDeepLink()")
      && !settings.contains("delivered ?? deepLink.pendingSettingsTarget"))
check("the button supplies one RTL-aware disclosure indicator hidden from VoiceOver",
      sharedRow.components(separatedBy: "Image(systemName: \"chevron.forward\")").count == 2
      && sharedRow.contains(".accessibilityHidden(true)") && !sharedRow.contains("chevron.right"))
check("root rows use native press feedback with no custom state or layout mutation",
      !sharedRow.contains("configuration.isPressed")
      && !sharedRow.contains("settingsRowPress")
      && !sharedRow.contains("heldSettingsRowID")
      && !sharedRow.contains("scaleEffect")
      && !sharedRow.contains("offset("))
check("only the settings list customizes the surface; no separate cell fill or path-driven pulse",
      !settings.contains(".listRowBackground(")
      && !settings.contains("SettingsTransitionFill") && !settings.contains("navPath.first == destination")
      && settings.contains(".scrollContentBackground(.hidden)") && settings.contains(".background(surface.ignoresSafeArea())")
      && settings.contains("traits.userInterfaceStyle == .dark || traits.accessibilityContrast == .high")
      && settings.contains("return .systemGroupedBackground")
      && !settings.contains("SettingsRowPressTracker")
      && !settings.contains("heldSettingsRowID"))
let settingsBody = section(settings, from: "var body: some View {", to: "/// A pushed page answers the row tap") ?? ""
check("Settings root keeps low-frequency body-build and first-appearance timing markers",
      settingsBody.contains("[SettingsSheet] body build took")
      && settingsBody.contains("initToAppear=")
      && settingsBody.contains("bodyToAppear="))
check("root navigation is never delayed by a manual asyncAfter push",
      !settings.contains("DispatchQueue.main.asyncAfter")
      && !settings.contains("pendingRouteStartedAt"))

print("\n[2b] iOS 16 interrupted transitions and measurement ownership")
let tap = section(settings, from: "private func pushTapped(", to: "private var hasPendingSettingsRoute:") ?? ""
let verify = section(tap, from: "let finish:", to: "let registered =") ?? ""
check("an idle tap commits immediately; only a live transition defers it",
      tap.contains("guard let coordinator = source.transition, let marker = source.marker else {\n            commitTap(")
      && tap.contains("coordinator.animate(alongsideTransition: nil)")
      && tap.contains("guard !context.isCancelled else { return }")
      && tap.contains("!registered && !coordinator.initiallyInteractive && !coordinator.isCancelled")
      && !tap.contains("Task.sleep") && !tap.contains("navigationGeneration &+="))
check("replay is bound to the same active visible page, ticket, path and presentation",
      verify.contains("marker === source.marker, Self.visibleOwner === owner")
      && verify.contains("ticket == owner.tapGeneration, !hasPendingSettingsRoute")
      && verify.contains("navPath == path || navPath == initialPath")
      && verify.contains("activationState == .foregroundActive")
      && verify.contains("source.confirmsVisiblePage(path) else { return }")
      && verify.contains("owner.tapGeneration &+= 1\n            commitTap(")
      && !verify.contains("navPath.append("))
check("new taps, route changes, deep-link reset and dismissal invalidate stale completions",
      tap.contains("owner.tapGeneration &+= 1")
      && appendAction.contains("rootSource.tapGeneration &+= 1")
      && settings.contains("publisher(for: UIApplication.willResignActiveNotification)")
      && settings.contains("private func resetSettingsPath() {\n        rootSource.tapGeneration &+= 1")
      && settings.contains("visibleOwner?.tapGeneration &+= 1\n        visibleOwner = nil"))
check("only an unmounted request can expire; never re-arm over a visible settings sheet",
      settings.contains("guard visibleOwner == nil else { return false }")
      && settings.contains("now - presentationArmedAt < 3.0"))
check("first appearance is measured once per owner, not once per value init or back swipe",
      !settings.contains("presentStart") && settings.contains("@State private var firstInitAt = ProcessInfo.processInfo.systemUptime")
      && settings.contains("guard !rootSource.measuredFirstAppearance else { return }")
      && settings.contains("rootSource.measuredFirstAppearance = true")
      && settings.contains("requestToAppear=")
      && ["rootSource", "skillsSource", "detailSource"].allSatisfy {
          settings.contains("@StateObject private var \($0) = SettingsTapSource()")
      })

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
check("the Skills destination pushes only once onto the current Settings path",
      destination.contains("case .skills:\n            return settingsPage(SkillsManagementView { skillId in")
      && destination.contains("pushTapped(.skillDetail(id: skillId), from: [.skills], source: skillsSource)")
      && destination.contains("SettingsTapMarker(source: skillsSource, route: dest)"))
check("skill detail and read-only files use distinct typed destinations, without duplicate sheet or Done",
      destination.contains("case .skillDetail(let skillId):\n            return settingsPage(SkillDetailView(skillId: skillId) { path in")
      && destination.contains("pushTapped(.skillFile(id: skillId, path: path),")
      && destination.contains("from: [.skills, .skillDetail(id: skillId)], source: detailSource)")
      && destination.contains("SettingsTapMarker(source: detailSource, route: dest)")
      && destination.contains("case .skillFile(let id, let path):\n            return settingsPage(SkillFileScreen(skillId: id, relativePath: path))")
      && !destination.contains(".sheet(") && !destination.contains("navPath.removeLast()"))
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
// The searchable list never installs a second navigation stack or detail presenter.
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
check("the Settings file row forwards only a relative path, not the document",
      fileRow.contains("SettingsActionButton {")
      && fileRow.contains("onOpenFile(relativePath)")
      && !fileRow.contains("NavigationLink")
      && !fileRow.contains("SkillFileDetailView"))
check("the read-only bridge uses viewport dimensions only, never SwiftUI text state",
      editor.contains("struct SkillPreviewViewport: UIViewControllerRepresentable")
      && editor.contains("return CGSize(width: width, height: height)")
      && !editor.contains("@Binding") && !editor.contains("@ObservedObject")
      && !editor.contains("struct SkillFileEditorView")
      && !fileRow.contains("@State") && !fileRow.contains("@ObservedObject")
      && !fileRow.contains("@Binding")
      && !fileRow.contains("TextEditor(text: $content)")
      && !fileRow.contains(".onChange(of: content)"))
check("only the editor uses a full-screen UIKit controller; the preview has bounded reusable cells",
      editor.contains("nav.modalPresentationStyle = .fullScreen")
      && editor.contains("UINavigationController(rootViewController: editor)")
      && !editor.contains("UINavigationController(rootViewController: preview)")
      && editor.contains("tableView.dequeueReusableCell(withIdentifier: \"chunk\", for: indexPath)")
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
