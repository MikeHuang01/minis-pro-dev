#!/usr/bin/env swift
// [T-composer-thinking-strength] The composer keeps a compact neutral entry
// beside "/"; its page-hosted sheet uses the same native grouped picker on all
// supported iOS versions. The slash command and setThinkingLevel path remain.
//
// Run: swift ComposerThinkingControlTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}
func code(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
/// The text between two anchors, or "" when either is missing (a missing
/// anchor must fail the assertion that uses it, never crash the run).
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let s = text.range(of: start),
          let e = text.range(of: end, range: s.upperBound..<text.endIndex) else { return "" }
    return String(text[s.upperBound..<e.lowerBound])
}

// The composer's data remains model-derived, and Off plus the declared tiers
// are rendered by ThinkingLevelSheetView without inventing a ladder.
enum Level: String, CaseIterable { case off, low, medium, high, xhigh, max, ultra }
func pickerLevels(_ levels: [Level]) -> [Level] { [.off] + levels.filter { $0 != .off } }
check("sparse models keep their own tiers plus Off", pickerLevels([.high, .max]) == [.off, .high, .max])
check("Off is not duplicated", pickerLevels([.off, .low, .high]) == [.off, .low, .high])
check("full ladder order is preserved", pickerLevels([.low, .medium, .high, .xhigh, .max]) == [.off, .low, .medium, .high, .xhigh, .max])

let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let button = source("Views/Chat/AIChatView/Composer/ThinkingStrengthButton.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
let nav = source("Views/Chat/AIChatView/AIChatView+NavigationTitle.swift")
let sheet = source("Views/Chat/AssistantBlockView.swift")
let popups = source("Views/Chat/AIChatView/AIChatView+InputPopups.swift")

let rowStart = controls.range(of: "var inputBottomRow: AnyView")
let rowEnd = controls.range(of: "private static let readAloudRowFixedWidth")
let row = (rowStart != nil && rowEnd != nil) ? String(controls[rowStart!.upperBound..<rowEnd!.lowerBound]) : ""
check("the composer row exists and has its thinking control", !row.isEmpty && row.contains("thinkingStrengthButton"))
check("thinking control stays after slash in the classic row", row.contains("slashMenuButton\n                // [T-composer-thinking-strength]") && row.range(of: "slashMenuButton")!.upperBound < row.range(of: "thinkingStrengthButton")!.lowerBound)
check("Claude model capsule remains, without extra thinking pill", row.contains("if isClaudeComposer {\n                modelCapsuleButton\n            } else {\n                slashMenuButton"))
check("voice and edit rows still avoid width competition", controls.contains("if !voiceInputActive, vm.editingMessageIndex == nil {\n            ThinkingStrengthButton("))
check("capability and level remain view-model values", controls.contains("levels: vm.availableThinkingLevels") && controls.contains("current: vm.currentThinkingLevel") && controls.contains("supported: vm.currentModelSupportsReasoning"))
check("button opens page-hosted picker without changing the level", controls.contains("let sheetPresented = $showComposerThinkingSheet") && controls.contains("onOpen: { sheetPresented.wrappedValue = true }") && button.contains("let onOpen: () -> Void"))
check("picker choice uses the existing setThinkingLevel path", controls.contains("vm.setThinkingLevel(level)"))
check("no VM setThinkingLevel implementation was altered", !controls.contains("func setThinkingLevel"))

check("button has no blue active styling", !code(button).contains("Color.accentColor") && !code(button).contains("isActive"))
let pressStyle = source("Views/Shared/PressHighlightButtonStyle.swift")
check("entry matches neighboring height, stays compact, and keeps neutral press feedback",
       button.contains(".font(.system(size: 11, weight: .medium))")
       && button.contains("HStack(spacing: 2)")
       && button.contains(".padding(.horizontal, 4)")
       && button.contains(".frame(height: 34)")
       && button.contains(".frame(maxWidth: current.displayName.count <= 3 ? 64 : 72)")
       && button.contains(".frame(width: 12, height: 12)")
       && button.contains(".contentShape(Capsule())")
       && button.contains("fill(ChatColors.inputIconBg)")
       && button.contains("Capsule().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.75)")
       && button.contains(".buttonStyle(PressHighlightButtonStyle(shape: Capsule()))")
       && pressStyle.contains("PressFeedback.overlayTint(colorScheme)")
       && pressStyle.contains("accessibilityReduceMotion")
       && !pressStyle.contains("Color.accentColor"))
check("current level stays visible and accessible", button.contains("Text(current.displayName)") && button.contains("accessibilityValue(Text(verbatim: accessibilityValue))"))
check("button does not alter focus or slash menu", !code(button).contains("inputFocused") && !code(button).contains("showSlashMenu") && !code(button).contains("resignFirstResponder"))

check("page host presents the shared grouped picker", controls.contains("var composerThinkingSheetHost: some View") && controls.contains("ThinkingLevelSheetView(") && controls.contains("usesComposerStyle: true"))
check("old iOS keeps the same SwiftUI sheet with explicit Done", controls.contains(".sheet(isPresented: sheetPresented)") && controls.contains("[vm, sheetPresented]") && sheet.contains("Button(AppLocalized(\"Done\"))") && sheet.contains("presentationMode.wrappedValue.dismiss()"))
check("picker uses composer-only native inset grouped list", sheet.contains("ThinkingLevelListStyle(grouped: usesComposerStyle)") && sheet.contains("content.listStyle(InsetGroupedListStyle())"))
check("existing model picker keeps default appearance", sheet.contains("usesComposerStyle: Bool = false") && source("Views/Providers/SessionModelPicker.swift").contains("ThinkingLevelSheetView("))
check("legacy picker row retains its original default button style", sheet.contains("ThinkingLevelRowInteraction(composerStyle: usesComposerStyle") && sheet.contains("if composerStyle") && sheet.contains("content\n        }"))
check("Off and enabled tiers are separate groups", sheet.contains("thinkingRow(level: .off") && sheet.contains("if !enabledLevels.isEmpty") && sheet.contains("ForEach(enabledLevels"))
// [T-r11-thinking-icon] Every row draws the same bulb-with-sparkle
// `ThinkingIcon` asset as the composer control (R10's plain SF Symbol
// `lightbulb` was rejected on device). The native inset-grouped list and the
// regular/secondary → semibold/primary selection styling stay as R10.
let thinkingSheet = between(sheet, "struct ThinkingLevelSheetView: View {", "// MARK: - Tool Copy Button")
check("the picker body was extracted for the icon assertions", !thinkingSheet.isEmpty)
check("every level row draws the same ThinkingIcon asset as the composer",
       thinkingSheet.contains("Image(\"ThinkingIcon\")")
       && thinkingSheet.contains(".renderingMode(.template)")
       && thinkingSheet.contains(".resizable()")
       && thinkingSheet.contains(".scaledToFit()")
       && thinkingSheet.contains(".frame(width: 16, height: 16)")
       && !thinkingSheet.contains("systemName: CompatSymbol.resolve(\"lightbulb\")"))
check("the composer still uses the same ThinkingIcon asset",
       button.contains("Image(\"ThinkingIcon\")"))
check("unselected rows use secondary gray and selected rows primary",
       thinkingSheet.contains(".foregroundColor(isSelected ? .primary : .secondary)")
       && !thinkingSheet.contains("let ink:")
       && !thinkingSheet.contains(".foregroundColor(ink)"))
check("only the selected row becomes semibold",
       thinkingSheet.contains("Text(level.displayName)\n                    .font(.body.weight(isSelected ? .semibold : .regular))\n                    .foregroundColor(isSelected ? .primary : .secondary)")
       && thinkingSheet.contains("Image(\"ThinkingIcon\")\n                    .renderingMode(.template)\n                    .resizable()\n                    .scaledToFit()\n                    .frame(width: 16, height: 16)\n                    .foregroundColor(isSelected ? .primary : .secondary)"))
check("each level keeps its text and the selected blue check",
      thinkingSheet.contains("Text(level.displayName)")
      && thinkingSheet.contains("CompatSymbol.resolve(\"checkmark\")")
      && thinkingSheet.contains(".foregroundColor(.blue)"))
check("page body installs new composer host", chat.contains("@State var showComposerThinkingSheet = false") && chat.contains(".background(composerThinkingSheetHost)"))
check("old top badge and sheet host are removed", !code(nav).contains("thinkingLevelBadge") && !code(nav).contains("thinkingLevelSheetHost") && !chat.contains("showThinkingLevelSheet"))
check("top model/provider and environment information remain", code(nav).contains("Text(modelName)") && code(nav).contains("detail.providerLabel") && code(nav).contains("environmentTag"))
check("/thinking slash command remains available", popups.contains("cmd.id == \"thinking\"") && popups.contains("vm.setThinkingLevel"))
check("composer keyboard handlers are untouched", controls.contains("composerActions.send(.caret(caret))") && source("Views/Chat/AIChatView/AIChatView+InputBar.swift").contains("case .returnKey: handleReturnKey(); return true"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
