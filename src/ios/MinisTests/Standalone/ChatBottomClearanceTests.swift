#!/usr/bin/env swift
// [T-chat-bottom-toolbar-clearance] The last line of a reply must not sit
// under the floating tool status bar above the composer.
//
// The list's bottom inset is built from the measured composer height plus the
// floating bar's height. Two things went wrong on device:
//   * the bar's soft shadow bleeds above its own frame, eating the 8pt
//     breathing room, so the last line touched the bar;
//   * before the bar's geometry landed (first frame of a turn) the inset was
//     built with a bar height of 0.
// The fix reserves the shadow bleed only while a bar is on screen and uses the
// bar's shipped minimum height until its measurement arrives. Hiding the bar
// must leave no leftover gap, and a reader who scrolled up must never be pulled
// back to the bottom.
//
// Run: swift ChatBottomClearanceTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

// MARK: - Mirror of the shipped inset arithmetic
let shadowBleed: CGFloat = 8
let minimumBarHeight: CGFloat = 38
let thumbnailBarHeight: CGFloat = 65

func floatingBarClearance(measured: CGFloat, bleed: CGFloat = shadowBleed) -> CGFloat {
    measured > 0 ? measured + bleed : 0
}
func bottomPad(inputBar: CGFloat, barMeasured: CGFloat, absorbed: CGFloat = 0) -> CGFloat {
    inputBar + floatingBarClearance(measured: barMeasured) + (barMeasured > 0 ? 24 : 12) - absorbed
}
func insetBarHeight(measured: CGFloat, hasBar: Bool) -> CGFloat {
    guard hasBar else { return 0 }
    return measured > 0 ? measured : minimumBarHeight
}

print("[1] Bar hidden → plain composer inset keeps natural clearance")
check("no bar: inset keeps only 12pt composer clearance",
      near(bottomPad(inputBar: 110, barMeasured: 0), 122))
check("no bar: no shadow bleed is reserved",
      near(floatingBarClearance(measured: 0), 0))
check("hidden bar reports 0 even if a stale measurement lingers",
      near(insetBarHeight(measured: 40, hasBar: false), 0))

print("[2] Bar visible → bar + shadow bleed + breathing room")
check("collapsed bar (38pt): inset clears bar, bleed and natural 24pt gap",
      near(bottomPad(inputBar: 110, barMeasured: minimumBarHeight), 110 + 38 + 8 + 24))
check("bar adds its height, shadow bleed and extra breathing room",
      bottomPad(inputBar: 110, barMeasured: 38) - bottomPad(inputBar: 110, barMeasured: 0) == 38 + shadowBleed + 12)
check("with preview thumbnail the taller bar is used",
      near(bottomPad(inputBar: 110, barMeasured: thumbnailBarHeight), 110 + 65 + 8 + 24))
check("thumbnail toggle changes the inset by exactly the bar growth",
      near(bottomPad(inputBar: 110, barMeasured: 65) - bottomPad(inputBar: 110, barMeasured: 38), 27))

print("[3] First frame of a turn: unmeasured bar uses its shipped minimum")
check("has bar but measured 0 → minimum height",
      near(insetBarHeight(measured: 0, hasBar: true), minimumBarHeight))
check("measured height wins once it lands",
      near(insetBarHeight(measured: thumbnailBarHeight, hasBar: true), thumbnailBarHeight))
check("first-frame inset already clears the bar",
      near(bottomPad(inputBar: 110, barMeasured: insetBarHeight(measured: 0, hasBar: true)), 110 + 38 + 8 + 24))

print("[4] Composer shrink absorption still composes with the bar clearance")
check("absorbed shrink is subtracted from the total",
      near(bottomPad(inputBar: 110, barMeasured: 38, absorbed: 12), 110 + 38 + 8 + 24 - 12))
check("bar disappearing releases bar-specific space, leaving 12pt natural gap",
      near(bottomPad(inputBar: 110, barMeasured: 38) - bottomPad(inputBar: 110, barMeasured: 0), 38 + 8 + 12)
      && near(bottomPad(inputBar: 110, barMeasured: 0) - 110, 12))
check("thumbnail disappearing ignores stale measurement even during a composer shrink",
      near(bottomPad(inputBar: 110, barMeasured: insetBarHeight(measured: 65, hasBar: false), absorbed: 15), 107))

// The status strip is optional: on the very first interruption there may be
// no usage, while a subsequent interruption retains the last session reading.
var stackCasesOK = true
for strip in [CGFloat(0), 21, 26.5] {
    for waiting in [CGFloat(0), 32] {
        for bar in [CGFloat(0), minimumBarHeight, thumbnailBarHeight] {
            let editor: CGFloat = 110
            let stack = editor + strip + waiting
            let baseline = bottomPad(inputBar: editor, barMeasured: bar) - editor
            let settled = bottomPad(inputBar: stack, barMeasured: bar) - stack
            let shrunk = bottomPad(inputBar: stack + 15, barMeasured: bar, absorbed: 15) - stack
            stackCasesOK = stackCasesOK && near(baseline, settled) && near(baseline, shrunk)
        }
    }
}
check("telemetry and suspension rows never consume the clearance or double-count the floating bar", stackCasesOK)

// MARK: - Source pins
let list = source("Agent/MessageList/CollectionViewMessageListV3/CollectionViewMessageListV3.swift")
let area = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")
let inputBar = source("Views/Chat/AIChatView/AIChatView+InputBar.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let thinking = source("Views/Chat/AIChatView/Composer/ThinkingStrengthButton.swift")
let mic = source("Views/Chat/AIChatView/Composer/MicButton.swift")
let toolSheet = source("Views/Chat/ToolLiveSheet.swift")
let footer = source("Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantFooterV3.swift")
let bridgeUpdates = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+BridgeUpdates.swift")

print("[5] List inset source")
let stackBody = between(inputBar, "private var composerStack: some View {", "var inputBar: some View {") ?? ""
let measuredStack = between(inputBar, "var inputBar: some View {", ".id(host)") ?? ""
check("the measured stack includes both optional siblings but excludes the separately measured tool preview",
      stackBody.contains("if vm.isSuspended {") && stackBody.contains("inputFieldOrWaveform")
      && stackBody.contains("\n            sessionTelemetryBar\n        }")
      && !stackBody.contains("floatingToolPreview") && !stackBody.contains("ComposerAnchorView("))
check("the normal observer and the re-entry fallback both measure the complete composer",
      measuredStack.contains("return composerStack\n            .background(ComposerAnchorView(anchor: composerAnchor)")
      && measuredStack.contains(".compatOnGeometryChange(for: CGRect.self)")
      && measuredStack.contains("let newH = frame.size.height")
      && measuredStack.contains("composerLiveHeight.report(newH)")
      && measuredStack.contains("inputBarHeight = newH") && area.contains("inputBarHeight: inputBarHeight,"))
check("shadow bleed is a named constant",
      list.contains("static let floatingBarShadowBleed: CGFloat = 8"))
check("clearance is added only when the bar is present",
      list.contains("let floatingBarClearance = floatingBarHeight > 0\n            ? floatingBarHeight + Self.floatingBarShadowBleed\n            : 0"))
check("bottomPad keeps the composer height, natural clearance and shrink absorption",
      list.contains("let composerGap: CGFloat = floatingBarHeight > 0 ? 24 : 12")
      && list.contains("let bottomPad: CGFloat = inputBarHeight + floatingBarClearance + composerGap - coord.composerShrink.absorbed"))
check("growing inset re-pins only for a follower or a near-bottom reader (history is never yanked)",
      list.contains("if coord.scrollMode == .autoScrolling || wasNearBottomBefore {"))
check("bar growth re-pins without the shrink glide (glide only when the inset shrank)",
      list.contains("if !wasSmaller {\n                    coord.glideContentDown(fromOffsetY: offsetBeforeBaseChange)\n                }"))

print("[6] Bar height reaches the list in every state")
let host = between(area, "var floatingToolPreview: some View {", "// MARK: - Floating Speech Button") ?? ""
check("bar height is measured from the bar view",
      host.contains(".compatOnGeometryChange(for: CGFloat.self) { proxy in\n                    proxy.size.height\n                } action: { newH in\n                    floatingBarHeight = newH\n                }"))
check("bar disappearing resets the height to 0",
      host.contains(".onDisappear {\n                    floatingBarHeight = 0\n                }"))
check("list receives the measured height, with the shipped minimum as first-frame fallback",
      area.contains("floatingBarHeight: Self.floatingBarInsetHeight(measured: floatingBarHeight,\n                                                               hasBar: hasFloatingPreview)"))
check("fallback helper returns 0 without a bar and the minimum with one",
      area.contains("guard hasBar else { return 0 }\n        return measured > 0 ? measured : floatingBarMinimumHeight")
      && area.contains("static let floatingBarMinimumHeight: CGFloat = 38"))
check("bar is still mounted whenever tool blocks exist (completed tools keep their bar)",
      host.contains("if !allToolBlocks.isEmpty {"))
check("thumbnail is inside the measured bar, so its taller height is what the list reserves",
      toolSheet.contains("if visible { thumbnail().zIndex(1) }")
      && toolSheet.contains(".frame(width: 100, height: 65)"))
check("collapsed bar keeps its 38pt minimum",
      toolSheet.contains(".frame(minHeight: 38)"))
check("list inset is recomputed on every update (keyboard, bar appear/hide, thumbnail)",
      list.contains("func updateUIViewController(_ vc: MessageListViewController, context: Context) {")
      && list.contains("let baseChanged = abs(coord.baseBottomInset - bottomPad) > 0.5"))

print("[7] Composer outline parity (plus / mic / slash / thinking capsule)")
check("plus button keeps its 0.5pt outline",
      controls.contains("let icon = Image(systemName: CompatSymbol.resolve(\"plus\"))")
      && controls.contains(".overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))"))
check("slash circle draws the outline inside the clipped shape",
      controls.contains(".overlay(Circle().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))")
      && !controls.contains(".overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))\n        }\n        .buttonStyle(PressHighlightButtonStyle(shape: Circle()))"))
check("model capsule (Claude row) uses the same inside 0.5pt outline",
      controls.contains(".overlay(Capsule().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5))"))
check("mic keeps its 0.5pt outline",
      mic.contains(".overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))"))
check("thinking capsule matches the same 0.5pt outline (size, glyph and text untouched)",
      thinking.contains(".overlay(Capsule().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5)")
      && !thinking.contains("lineWidth: 0.75")
      && thinking.contains(".frame(height: 34)")
      && thinking.contains("Image(\"ThinkingIcon\")")
      && thinking.contains("Text(current.displayName)"))
check("outline colour token is unchanged",
      source("Views/Chat/AIChatView/Support/ChatColors.swift").contains("static let inputIconBorder = Color(UIColor { traits in"))
check("bar still sits in the composer overlay stack above the input bar",
      chat.contains("floatingToolPreview\n                                // [T-in-chat-search] Leaves with the composer while searching."))

print("[8] Safe retry for an interrupted plain-text tail")
let banner = between(footer, "private var resumeBanner: some View {", "/// [T-usage-capsule-time]") ?? ""
check("compact interruption controls keep independent 44pt minimum tap targets outside the visible capsules",
      banner.components(separatedBy: ".padding(.horizontal, 12).padding(.vertical, 6)").count == 3
      && banner.components(separatedBy: ".clipShape(Capsule())\n                    .frame(minWidth: 44, minHeight: 44)\n                    .contentShape(Rectangle())").count == 3
      && banner.contains(".padding(.horizontal, 10).padding(.vertical, 2)"))
check("Resume remains separate and Retry is shown only for a non-empty all-text assistant reply",
      footer.contains("static func canSafelyRetryPlainReply(_ message: ChatMessage) -> Bool")
      && footer.contains("message.blocks.allSatisfy")
      && footer.contains("message.blocks.contains")
      && footer.contains("if Self.canSafelyRetryPlainReply(message), let onRetry = bridge.onRetry"))
check("resume and retry are independent actions in the interruption banner",
      footer.contains("if let onResume = bridge.onResume")
      && footer.contains("if Self.canSafelyRetryPlainReply(message), let onRetry = bridge.onRetry")
      && footer.contains("Button(action: onRetry)"))
check("footer height shape tracks when the safe retry affordance appears",
      bridgeUpdates.contains("let canSafelyRetryPlainReply: Bool")
      && bridgeUpdates.contains("canSafelyRetryPlainReply = bridge.canResume && bridge.onRetry != nil && BridgedAssistantFooterV3.canSafelyRetryPlainReply(message)")
      && bridgeUpdates.contains("vm.messages.dropLast().last?.id == questionID")
      && bridgeUpdates.contains("retryMsg(questionID)"))
check("dynamic footer re-layout re-pins only an auto-following, idle list",
      bridgeUpdates.contains("let shouldFollowFooterRelayout = isLast && scrollMode == .autoScrolling")
      && bridgeUpdates.contains("guard let self, self.scrollMode == .autoScrolling")
      && bridgeUpdates.contains("!cv.isTracking, !cv.isDragging, !cv.isDecelerating")
      && bridgeUpdates.contains("cv.contentOffset.y = maxOffset"))

print(failures == 0 ? "ALL PASSED" : "❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
