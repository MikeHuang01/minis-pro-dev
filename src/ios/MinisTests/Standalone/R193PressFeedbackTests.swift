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
check("settings root rows are type-erased value-driven NavigationLinks with complete row hit targets",
      settings.contains("NavigationLink(value: destination) {\n            label()")
      && !settings.contains("NavigationLink {\n            settingsDestination(destination)\n        } label: {")
      && settings.contains("private func settingsNavigationRow<Label: View>(")
      && settings.contains(") -> AnyView {")
      && settings.contains("AnyView(NavigationLink(value: destination) {")
      && settings.contains(".frame(maxWidth: .infinity, alignment: .leading)")
      && settings.contains(".contentShape(Rectangle())")
      && settings.contains("private var aboutFeedbackRow: AnyView"))
let transitionFill = between(settings, "struct SettingsTransitionFill: ViewModifier {", "struct SettingsSheet: View {")
check("R19.8 only committed pushes get an opaque row fill; nil restores the system card",
      settings.contains(".modifier(SettingsTransitionFill(selected: navPath.first == destination))")
      && settings.components(separatedBy: ".listRowBackground(").count == 2
      && transitionFill.contains(".listRowBackground(showing && selected && isEnabled ? PressFeedback.rowFill(colorScheme) : nil)")
      && !transitionFill.contains(".overlay") && !transitionFill.contains(".opacity(")
      && !settings.contains("SettingsRowPressTracker")
      && !settings.contains("settingsRowPress")
      && !settings.contains("heldSettingsRowID")
      && !settings.contains("SettingsNavigationRowButtonStyle"))
check("R19.8 transition is local, bounded, cancellable and cannot consume a swipe or activate a destination",
      transitionFill.contains("@State private var showing = false")
      && transitionFill.contains(".onChange(of: selected)")
      && transitionFill.contains("setShowing(active && isEnabled)")
      && transitionFill.contains(".onDisappear { setShowing(false) }")
      && transitionFill.contains(".task(id: showing)")
      && transitionFill.contains("reduceMotion ? 120_000_000 : 320_000_000")
      && transitionFill.contains("guard !Task.isCancelled else { return }")
      && !transitionFill.contains("Gesture") && !transitionFill.contains(".gesture(")
      && !transitionFill.contains(".onAppear") && !transitionFill.contains("navPath"))
check("session rows use the same Bot palette and asymmetric timing",
      rows.contains("PressFeedback.overlayTint(colorScheme)")
      && rows.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12)"))
check("no delayed manual navigation remains in the settings root",
      !settings.contains("DispatchQueue.main.asyncAfter") && !settings.contains("guard heldSettingsRowID"))
check("the shared settings row style owns padding, hit shape and pressed fill with no global state",
      shared.contains("struct SettingsRowButtonStyle: ButtonStyle")
      && shared.contains(".padding(.horizontal, 16)")
      && shared.contains(".padding(.vertical, 11)")
      && shared.contains(".contentShape(Rectangle())")
      && shared.contains("configuration.isPressed ? PressFeedback.rowFill(colorScheme) : Color.clear")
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
let permissionsBackgroundRow = between(permissions, "isBackgroundSheetPresented = true\n                } label: {", "Section {\n                Toggle(AppLocalized(\"Allow minis-config\")")
let permissionsApprovalRows = between(permissions, "private var approvalModeSection: some View {", "// MARK: - Section 2")
check("Permissions Background, approval-mode and device-capability rows use whole-row feedback",
      permissionsBackgroundRow.contains(".buttonStyle(SettingsRowButtonStyle())")
      && permissionsBackgroundRow.contains(".modifier(SettingsTransitionFill(selected: isBackgroundSheetPresented))")
      && !permissionsBackgroundRow.contains("SettingsNavigationButtonStyle()")
      && permissionsBackgroundRow.contains(".listRowInsets(EdgeInsets())")
      && permissionsBackgroundRow.contains("voiceCatalog.isReadyForCurrentLanguage")
      && permissionsApprovalRows.contains(".buttonStyle(SettingsRowButtonStyle())")
      && permissionsApprovalRows.contains(".listRowInsets(EdgeInsets())")
      && between(permissions, "device.probe()", "} header: {").contains(".buttonStyle(SettingsRowButtonStyle())")
      && !permissions.contains("PlainButtonStyle()")
      && !permissions.contains(".buttonStyle(.plain)"))

if failures > 0 {
    print("R193PressFeedbackTests FAILED (\(failures))")
    exit(1)
}
print("R193PressFeedbackTests passed")
