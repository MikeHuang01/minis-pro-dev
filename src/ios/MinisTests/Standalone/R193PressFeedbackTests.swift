#!/usr/bin/env swift
// R19.3: press feedback must reach full tint immediately on touch-down and stay
// visible briefly after a quick tap. The prior symmetric 0.12 s animation
// delayed the pressed tint until after a normal tap had already released, and
// the disabled-animation settings push removed the row before the release
// fade could be seen on device (user feedback: "点击深色阴影交互还是没有").
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let shared = read("Views/Shared/PressHighlightButtonStyle.swift")
let settings = read("Views/Settings/SettingsSheet.swift")
let rows = read("Views/ContentView/Sidebar/SessionListRows.swift")
let tools = read("Views/Settings/ToolsSettingsView.swift")
let permissions = read("Views/Settings/OffloadPermissionSettingsView.swift")
let picker = read("Views/Providers/UnifiedModelPicker.swift")
let skills = read("Views/Skills/SkillsManagementView.swift")
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

check("composer/thinking capsules use the Bot-tinted palette and fade only on release",
      shared.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12)")
      && shared.contains("PressFeedback.overlayTint(colorScheme)")
      && shared.contains("Color(red: 202.0 / 255.0, green: 201.0 / 255.0, blue: 208.0 / 255.0)")
      && shared.contains(".allowsHitTesting(false)"))
let rootRow = between(settings, "private func settingsNavigationRow<Label: View>(", "private var providersSection: AnyView {")
check("settings root buttons use the lazy typed destination, without competing link selection",
      rootRow.contains(") -> AnyView {")
      && rootRow.contains("AnyView(SettingsActionButton {\n            pushSettings(destination)")
      && !rootRow.contains("NavigationLink") && !rootRow.contains("settingsDestination(destination)")
      && rootRow.contains(".frame(maxWidth: .infinity, alignment: .leading)")
      && rootRow.contains(".listRowInsets(EdgeInsets())") && rootRow.contains(".contentShape(Rectangle())")
      && settings.contains("private var aboutFeedbackRow: AnyView"))
let actionButton = between(settings, "struct SettingsActionButton<Label: View>: View {", "struct SettingsSheet: View {")
let committedTap = between(actionButton, "Button {", "} label: {")
let releaseFeedback = between(actionButton, ".task(id: activation)", "private func setHighlight(")
let rowStyle = between(shared, "struct SettingsRowButtonStyle: ButtonStyle {", "struct SettingsNavigationButtonStyle: ButtonStyle {")
check("one native button owns both touch-down and committed row feedback",
      actionButton.contains("guard now - lastActionAt >= 0.25 else { return }")
      && actionButton.contains("lastActionAt = now\n            setHighlight(true)\n            action()")
      && committedTap.contains("guard now - lastActionAt >= 0.25 else { return }")
      && !committedTap.contains("activated") && !committedTap.contains("Task.sleep")
      && releaseFeedback.contains("guard activated else { return }")
      && releaseFeedback.contains("catch { return }") && !releaseFeedback.contains("action()")
      && actionButton.contains(".buttonStyle(SettingsRowButtonStyle(activated: activated))")
      && rowStyle.components(separatedBy: ".background(").count == 2
      && rowStyle.contains("(configuration.isPressed || activated) && isEnabled")
      && !settings.contains(".listRowBackground(") && !settings.contains("SettingsTransitionFill")
      && !settings.contains("SettingsLinkStyle") && !actionButton.contains(".onChange(")
      && !settings.contains("SettingsRowPressTracker")
      && !settings.contains("settingsRowPress")
      && !settings.contains("heldSettingsRowID")
      && !settings.contains("SettingsNavigationRowButtonStyle"))
check("the cancellable timeout only clears an activation and never starts navigation or holds a cancelled swipe",
      actionButton.contains("@State private var activated = false")
      && actionButton.contains("private func setHighlight(_ on: Bool) {\n        // A busy main thread may batch both writes in one SwiftUI update.\n        // A generation is not tied to whether a previous Task got scheduled.\n        activation &+= 1\n        activated = on\n    }")
      && actionButton.components(separatedBy: "setHighlight(true)").count == 2
      && actionButton.components(separatedBy: "setHighlight(false)").count == 2
      && actionButton.components(separatedBy: "action()").count == 2
      && actionButton.contains(".onDisappear { activated = false }")
      && actionButton.contains(".task(id: activation)")
      && actionButton.contains("reduceMotion ? 120_000_000 : 320_000_000")
      && actionButton.contains("guard !Task.isCancelled, token == activation else { return }\n            setHighlight(false)")
      && !actionButton.contains("Gesture") && !actionButton.contains(".gesture(") && !actionButton.contains("navPath"))
let pickerStyle = between(picker, "private struct SelectionStyle: ButtonStyle", "private func groupRow(")
let pickerRow = between(picker, "private struct SelectionRowFill: ViewModifier", "private struct SelectionStyle: ButtonStyle")
check("picker group, member and direct rows paint behind their siblings without enlarging the hit region",
      pickerStyle.contains(".preference(key: SelectionPressed.self, value: configuration.isPressed)")
      && !pickerStyle.contains(".background(")
      && pickerRow.contains("content.backgroundPreferenceValue(SelectionPressed.self)")
      && pickerRow.contains("pressed ? PressFeedback.rowFill(scheme) : Color.clear")
      && pickerRow.contains(".allowsHitTesting(false)")
      && picker.components(separatedBy: ".modifier(SelectionRowFill())").count - 1 == 3
      && picker.components(separatedBy: "                quickTestButton(entry)\n                    .padding(.trailing, 10)\n            }\n        }\n        .modifier(SelectionRowFill())").count - 1 == 2
      && picker.contains("if !isCompaction {\n                quickTestButton(entry)")
      && picker.contains("if !isSystem { memberQuota(entry) }\n                quickTestButton(entry)"))
check("session rows use the same Bot palette and asymmetric timing",
      rows.contains("PressFeedback.overlayTint(colorScheme)")
      && rows.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12)"))
check("no delayed manual navigation remains in the settings root",
      !settings.contains("DispatchQueue.main.asyncAfter") && !settings.contains("guard heldSettingsRowID"))
check("settings root Bot press fill stays in the requested 267–400 ms window",
      actionButton.contains("reduceMotion ? 120_000_000 : 320_000_000"))
let discovery = read("Agent/Network/LocalDiscoveryToggle.swift")
check("the discovery switch uses the root rows' insets and 47 pt label, not a padded switch",
      settings.contains("LocalDiscoveryToggle()\n                .listRowInsets(EdgeInsets())")
      && discovery.contains("Toggle(isOn: Binding(")
      && discovery.contains("SettingsRowIcon(symbol: \"dot.radiowaves.left.and.right\"")
      && discovery.contains(".frame(maxWidth: .infinity, alignment: .leading)\n            .padding(.vertical, 11)")
      && discovery.contains(".padding(.horizontal, 16)")
      && discovery.contains(".accessibilityHint(Self.explanation)"))
let skillRow = between(skills, "ForEach(filteredSkills) { skill in", ".onDelete { offsets in")
check("skill detail and chevron use native buttons; toggle remains independent",
      skillRow.components(separatedBy: "Button {").count >= 3
      && !skillRow.contains("onTapGesture")
      && skillRow.contains("PressHighlightButtonStyle(shape: RoundedRectangle(cornerRadius: 8))")
       && skillRow.contains("Toggle(AppLocalized(\"\"), isOn:"))
let providerSearchFooter = between(read("R20UI/R29adv41ProviderSettings.swift"),
                                   "private func providerWebSearchSection(",
                                   "private func webSearchStatus(")
check("provider web-search footer reuses the Bot 28 source wording and retains the global gate",
      providerSearchFooter.contains("The adapter that answers the web_search tool for this provider.")
      && providerSearchFooter.contains("Automatic picks it from the provider's protocol, address and sign-in")
      && providerSearchFooter.contains("The Agent Tools Web Search switch is still the global tool switch."))
check("the shared settings row style owns padding, hit shape and pressed fill with no global state",
      shared.contains("struct SettingsRowButtonStyle: ButtonStyle")
      && shared.contains(".padding(.horizontal, 16)")
      && shared.contains(".padding(.vertical, 11)")
      && shared.contains(".contentShape(Rectangle())")
      && rowStyle.contains("? PressFeedback.rowFill(colorScheme) : Color.clear")
      && !shared.contains("@StateObject")
      && !shared.contains(".listRowBackground("))
check("R19.6 Bot-parity durable press: fill on touch-down, hold after touch-up, release when the destination responds",
      shared.contains("struct SettingsNavigationButtonStyle: ButtonStyle")
      && shared.contains("configuration.isPressed || isHolding")
      && shared.contains("onChange(of: configuration.isPressed)")
      && shared.contains("Minis.SettingsNavigationResolved")
      && shared.contains("static func resolve()")
      && shared.contains("static func resolveAfterPresentation()")
      && shared.contains("func settingsNavigationResponse()")
      && shared.contains("struct SettingsNavigationPlainButtonStyle: ButtonStyle")
      && shared.contains("func settingsRowPressFeedback(holdsUntilResponse: Bool = false)"))
check("R19.6 rows that navigate use the durable style and report the destination's appearance",
      settings.contains(".settingsNavigationResponse()")
      && permissions.contains(".sheet(isPresented: $isBackgroundSheetPresented) {")
      && permissions.contains(".settingsNavigationResponse()")
      && tools.contains("JITSetupSheet(attached: $jitDebugger).settingsNavigationResponse()")
      && tools.contains("RuntimeEnvironmentSheet(destination: destination).settingsNavigationResponse()"))
let toolsRuntimeRow = between(tools, "private func runtimeDestinationRow(", "private var environmentOptions")
check("Tools runtime destination rows use the shared whole-row feedback without label padding",
      toolsRuntimeRow.contains(".buttonStyle(SettingsNavigationButtonStyle())")
      && toolsRuntimeRow.contains(".listRowInsets(EdgeInsets())")
      && !toolsRuntimeRow.contains(".buttonStyle(.plain)")
      && !toolsRuntimeRow.contains(".padding("))
check("Tools search, scheduled-task, tool-loading and system-change rows use whole-row feedback",
      between(tools, "showWebSearchSettings = true", "} footer: {").contains(".buttonStyle(SettingsNavigationButtonStyle())")
      && between(tools, "showScheduledTasks = true", "} footer: {").contains(".buttonStyle(SettingsNavigationButtonStyle())")
      && between(tools, "private var toolLoadingSection: some View {", "private var jitReady").contains(".buttonStyle(SettingsRowButtonStyle())")
      && between(tools, "struct SystemChangesView: View {", "private func reload()").contains(".buttonStyle(SettingsRowButtonStyle())"))
let permissionsBackgroundRow = between(permissions, "SettingsActionButton {\n                    isBackgroundSheetPresented = true", "Section {\n                Toggle(AppLocalized(\"Allow minis-config\")")
let permissionsApprovalRows = between(permissions, "private var approvalModeSection: some View {", "// MARK: - Section 2")
let linuxStyle = between(read("Views/Settings/RuntimeJITSettingsSection.swift"), "struct LinuxActionStyle: ButtonStyle {", "struct RuntimeJITRegionUsageView: View {")
check("Permissions Background, approval-mode and device-capability rows use whole-row feedback",
      permissionsBackgroundRow.contains("SettingsActionButton {")
      && !permissionsBackgroundRow.contains("SettingsTransitionFill")
      && !permissionsBackgroundRow.contains("SettingsNavigationButtonStyle()")
      && permissionsBackgroundRow.contains(".listRowInsets(EdgeInsets())")
      && permissionsBackgroundRow.contains("voiceCatalog.isReadyForCurrentLanguage")
      && permissionsApprovalRows.contains(".buttonStyle(SettingsRowButtonStyle())")
      && permissionsApprovalRows.contains(".listRowInsets(EdgeInsets())")
      && between(permissions, "device.probe()", ".disabled(device.isProbing)").contains(".buttonStyle(LinuxActionStyle())")
      && linuxStyle.contains(".frame(maxWidth: .infinity, minHeight: 44)")
      && linuxStyle.contains(".contentShape(Rectangle())")
      && linuxStyle.contains("configuration.isPressed") && !linuxStyle.contains(".background(")
      && !permissions.contains("PlainButtonStyle()")
      && !permissions.contains(".buttonStyle(.plain)"))

if failures > 0 {
    print("R193PressFeedbackTests FAILED (\(failures))")
    exit(1)
}
print("R193PressFeedbackTests passed")
