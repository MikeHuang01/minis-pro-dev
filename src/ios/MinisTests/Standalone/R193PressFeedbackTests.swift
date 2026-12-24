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

check("composer/thinking capsules use the Bot-tinted palette and fade only on release",
      shared.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12)")
      && shared.contains("PressFeedback.overlayTint(colorScheme)")
      && shared.contains("Color(red: 202.0 / 255.0, green: 201.0 / 255.0, blue: 208.0 / 255.0)")
      && shared.contains(".allowsHitTesting(false)"))
check("settings rows paint the full-width Bot fill instead of an inset dark rectangle",
      settings.contains(".listRowBackground(")
      && settings.contains("settingsRowPress.pressedID == id || heldSettingsRowID == id")
      && settings.contains("PressFeedback.rowFill(settingsColorScheme)")
      && settings.contains(".buttonStyle(SettingsNavigationRowButtonStyle(id: id, tracker: settingsRowPress))")
      && !settings.contains("Color.primary.opacity(heldSettingsRowID == id"))
check("settings press state is reported strictly from Button isPressed",
      settings.contains("onChange(of: configuration.isPressed)")
      && settings.contains("tracker.setPressed(id, isPressed)"))
check("session rows use the same Bot palette and asymmetric timing",
      rows.contains("PressFeedback.overlayTint(colorScheme)")
      && rows.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12)"))
check("a quick tap holds the settings row dark for 0.12 s before the push",
      settings.contains("@State private var heldSettingsRowID: String?")
      && settings.contains("heldSettingsRowID = id")
      && settings.contains("deadline: .now() + 0.12")
      && settings.contains("settingsRowPress.pressedID == id || heldSettingsRowID == id"))
check("double taps during the hold cannot push twice",
      settings.contains("guard heldSettingsRowID == nil else { return }"))
check("the full-row background cannot intercept the tap",
      settings.contains(".listRowBackground(")
      && shared.contains(".allowsHitTesting(false)"))

if failures > 0 {
    print("R193PressFeedbackTests FAILED (\(failures))")
    exit(1)
}
print("R193PressFeedbackTests passed")
