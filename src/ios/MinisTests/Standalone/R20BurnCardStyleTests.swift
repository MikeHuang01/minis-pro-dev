// Source contract for the blank-chat burn/tools cards. No UIKit/SwiftUI
// rendering is claimed here: the color roles and WCAG ratios are checked from
// the shipping token source. Run: swift R20BurnCardStyleTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ relative: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}
func count(_ needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}
func all(_ conditions: [Bool]) -> Bool {
    for condition in conditions where !condition { return false }
    return true
}
var failed = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failed += 1 }
}

let palette = read("R20UI/R20BurnCardPalette.swift")
let burn = read("Views/Chat/AIChatView/AIChatView+Burn.swift")
let settings = read("R20UI/BurnSettingsView.swift")
let strings = read("R20UI/R20UIStrings.swift")
check("palette/burn sources readable", !palette.isEmpty && !burn.isEmpty)
let cards = between(burn, "private struct R20BlankSessionCards: View {", "private struct R20BurnOptionsView: View {")
check("blank-card source section is nonempty", !cards.isEmpty)
let options = burn.replacingOccurrences(of: cards, with: "")

// --- Token table: only the two scheme branches produce rendered colors. ---
let declared = between(palette, "enum R20BurnCardPalette {", "\n}\n")
let body = declared.replacingOccurrences(of: "\n", with: " ")
let roleNames = ["warmSurfaceTop", "warmSurfaceBottom", "warmBorderTop", "warmBorderBottom", "warmTitle",
                 "warmFlame", "warmSubtitle", "warmDivider", "warmAccent", "warmToggle",
                 "neutralSurface", "neutralTitle", "neutralSecondary", "neutralDivider"]
var tokens: [String: (light: UInt32, dark: UInt32)] = [:]
let expression = try NSRegularExpression(pattern: #"static let ([a-zA-Z]+) = adaptive\(light: 0x([0-9A-Fa-f]{6}), dark: 0x([0-9A-Fa-f]{6})\)"#)
let nsBody = body as NSString
for match in expression.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) {
    let name = nsBody.substring(with: match.range(at: 1))
    let light = UInt32(nsBody.substring(with: match.range(at: 2)), radix: 16)!
    let dark = UInt32(nsBody.substring(with: match.range(at: 3)), radix: 16)!
    tokens[name] = (light, dark)
}
func color(_ role: String, _ scheme: String) -> UInt32 {
    let token = tokens[role]!
    return scheme == "light" ? token.light : token.dark
}
check("palette declares 14 semantic roles with explicit light/dark values", all([
    tokens.count == 14,
    roleNames.allSatisfy { tokens[$0] != nil },
    count("static let ", in: declared) == 14
]))
check("adaptive resolver reads UIColor traits and returns opaque RGB", all([
    palette.contains("let value = traits.userInterfaceStyle == .dark ? dark : light"),
    palette.contains("Color(uiColor: UIColor { traits in"),
    palette.contains("alpha: 1"),
    !palette.contains("UIColor(red: ")
]))
check("every role differs between light and dark appearance", tokens.values.allSatisfy { $0.light != $0.dark })

func channels(_ hex: UInt32) -> [Double] {
    [Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF)]
}
func linear(_ value: Double) -> Double {
    let x = value / 255
    return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
}
func luminance(_ hex: UInt32) -> Double {
    let rgb = channels(hex).map(linear)
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
}
func contrast(_ one: UInt32, _ two: UInt32) -> Double {
    let (hi, lo) = (max(luminance(one), luminance(two)), min(luminance(one), luminance(two)))
    return (hi + 0.05) / (lo + 0.05)
}
func saturation(_ hex: UInt32) -> Double {
    let rgb = channels(hex)
    let high = rgb.max() ?? 0
    let low = rgb.min() ?? 0
    return (high - low) / max(high, 1)
}
func chroma(_ hex: UInt32) -> Double {
    let rgb = channels(hex)
    return (rgb.max() ?? 0) - (rgb.min() ?? 0)
}
let white: UInt32 = 0xFFFFFF, black: UInt32 = 0x000000
let lightSurfaces = [color("warmSurfaceTop", "light"), color("warmSurfaceBottom", "light")]
let darkSurfaces = [color("warmSurfaceTop", "dark"), color("warmSurfaceBottom", "dark")]
// Bot video frame 008.jpg (520x1124): the card's dominant interior before the
// tools deck sampled #FCEDE6. r20c's low-alpha yellow wash in frame 005
// sampled #FBF1D6..#FDF7DF and was washed out. The light anchor below is peach.
for (appearance, surfaces) in [("light", lightSurfaces), ("dark", darkSurfaces)] {
    let label = "\(appearance):"
    check("\(label) warm gradient is visible between its two ends", contrast(surfaces[0], surfaces[1]) >= 1.08)
    let minimumSaturation = appearance == "light" ? 0.08 : 0.35
    check("\(label) warm surface is peach/orange, not neutral gray", surfaces.allSatisfy { saturation($0) >= minimumSaturation })
    for (role, minimum) in [("warmTitle", 7.0), ("warmSubtitle", 4.5), ("warmFlame", 4.5), ("warmAccent", 4.5)] {
        let ink = color(role, appearance)
        check("\(label) \(role) >= \(minimum):1 over both gradient stops", surfaces.allSatisfy { contrast(ink, $0) >= minimum })
    }
    let accent = color("warmAccent", appearance)
    let title = color("warmTitle", appearance)
    check("\(label) title is distinct from duration accent", contrast(title, accent) >= 1.8)
    for role in ["warmFlame", "warmAccent", "warmToggle"] {
        let rgb = channels(color(role, appearance))
        check("\(label) \(role) is warm orange/red (R>G>B)", rgb[0] > rgb[1] && rgb[1] > rgb[2])
    }
}
let lightTop = color("warmSurfaceTop", "light")
check("light: warm surface is anchored within two RGB steps of Bot peach #FCEDE6", all([
    abs(Int((lightTop >> 16) & 0xFF) - 0xFC) <= 2,
    abs(Int((lightTop >> 8) & 0xFF) - 0xED) <= 2,
    abs(Int(lightTop & 0xFF) - 0xE6) <= 2
]))
check("light: peach is warmer and more visible than r20c yellow wash", all([
    (lightTop >> 8 & 0xFF) < 240,
    lightSurfaces.allSatisfy { channels($0)[0] > channels($0)[1] && channels($0)[1] > channels($0)[2] }
]))
let lightBorderBottom = color("warmBorderBottom", "light")
check("light: border is more visible than old 30% orange wash over white", all([
    contrast(lightBorderBottom, white) >= 2.0,
    lightSurfaces.allSatisfy { contrast(lightBorderBottom, $0) >= 1.6 }
]))
check("dark: warm surface is brown-peach, not pale yellow or black", all([
    darkSurfaces.allSatisfy { saturation($0) >= 0.35 },
    darkSurfaces.allSatisfy { channels($0)[0] > channels($0)[1] && channels($0)[1] >= channels($0)[2] },
    contrast(color("warmBorderTop", "dark"), black) >= 3.0
]))

for (appearance, page) in [("light", white), ("dark", black)] {
    let label = "\(appearance):"
    let surface = color("neutralSurface", appearance)
    let title = color("neutralTitle", appearance)
    let secondary = color("neutralSecondary", appearance)
    let divider = color("neutralDivider", appearance)
    check("\(label) tools group is neutral gray, not tinted blue/green", chroma(surface) <= 4)
    check("\(label) tools group is visible against page", contrast(surface, page) >= 1.15)
    check("\(label) tool title >= 4.5:1 on neutral deck", contrast(title, surface) >= 4.5)
    check("\(label) tool counts and disclosure >= 4.5:1 on neutral deck", contrast(secondary, surface) >= 4.5)
    check("\(label) tool divider is a visible hairline on neutral deck", contrast(divider, surface) >= 1.2)
}
check("dark: neutral deck is lifted above warm surfaces and black canvas", all([
    luminance(color("neutralSurface", "dark")) > luminance(darkSurfaces[0]),
    contrast(color("neutralSurface", "dark"), black) >= 1.2
]))
check("dark: orange toggle is >= 3:1 against white thumb and >= 4.5:1 against black canvas", all([
    contrast(color("warmToggle", "dark"), white) >= 3.0,
    contrast(color("warmToggle", "dark"), black) >= 4.5
]))
check("light: orange toggle is >= 3:1 against white thumb", contrast(color("warmToggle", "light"), white) >= 3.0)

// --- Wiring: both modes and both surfaces are driven by the token roles. ---
let warmRole = "R20BurnCardPalette.warm"
let neutralRole = "R20BurnCardPalette.neutral"
check("warm card uses the gradient only when burn is ON", all([
    cards.contains("? [R20BurnCardPalette.warmSurfaceTop, R20BurnCardPalette.warmSurfaceBottom]"),
    cards.contains("[R20BurnCardPalette.neutralSurface, R20BurnCardPalette.neutralSurface]"),
    cards.contains("startPoint: .topLeading, endPoint: .bottomTrailing"),
    count("LinearGradient(", in: cards) == 2
]))
check("warm border is a visible one-point gradient only when burn is ON", all([
    cards.contains("? [R20BurnCardPalette.warmBorderTop, R20BurnCardPalette.warmBorderBottom]"),
    cards.contains("RoundedRectangle(cornerRadius: 16)\n                    .stroke("),
    cards.contains("lineWidth: 1"),
    count("R20BurnCardPalette.warmBorderTop", in: cards) == 1,
    count("R20BurnCardPalette.warmBorderBottom", in: cards) == 1
]))
check("old yellow wash / faint alpha stroke / system-orange card colors are gone", all([
    !cards.contains("Color.orange.opacity"),
    !cards.contains("Color.yellow"),
    !cards.contains("foregroundColor(burn ? .orange : .secondary)"),
    !cards.contains("stroke(burn ? Color.orange"),
    !cards.contains(".tint(.orange)")
]))
let flameSource = "Image(systemName: burn ? \"flame.fill\" : \"flame\")"
check("flame icon carries warm accent; title stays soft-white or deep-brown text", all([
    cards.contains(flameSource),
    cards.contains("foregroundColor(burn ? R20BurnCardPalette.warmFlame : R20BurnCardPalette.neutralSecondary)"),
    cards.contains("Text(R20UIStrings.burnTitle)"),
    cards.contains("foregroundColor(burn ? R20BurnCardPalette.warmTitle : R20BurnCardPalette.neutralTitle)")
]))
check("burn switch tint is the adaptive warm orange role", count(".tint(R20BurnCardPalette.warmToggle)", in: cards) == 1)
check("burn state and title use warm roles", all([
    count("R20BurnCardPalette.warmTitle", in: cards) == 2,
    cards.contains("R20BurnCardPalette.warmFlame"),
    cards.contains("R20BurnCardPalette.warmSubtitle"),
    cards.contains("R20BurnCardPalette.warmToggle")
]))
let accent = "R20BurnCardPalette.warmAccent"
check("clock icon and duration menu text/chevron share warm accent", all([
    cards.contains("Image(systemName: \"clock\")"),
    cards.contains("Text(R20UIStrings.duration(vm.r20BurnDurationSeconds)).foregroundColor(" + accent + ")"),
    cards.contains("font(.caption2).foregroundColor(" + accent + ")"),
    count(accent, in: cards) == 3
]))
check("warm card divider uses warm hairline role", all([
    cards.contains("Divider().overlay(R20BurnCardPalette.warmDivider)"),
    count("R20BurnCardPalette.warmDivider", in: cards) == 1
]))
let neutralSecondary = "R20BurnCardPalette.neutralSecondary"
check("tools card and both dividers use adaptive neutral roles", all([
    cards.contains(".background(R20BurnCardPalette.neutralSurface)"),
    count("Divider().overlay(R20BurnCardPalette.neutralDivider)", in: cards) == 2,
    !cards.contains("Color(uiColor: .secondarySystemGroupedBackground)"),
    cards.contains(".foregroundColor(R20BurnCardPalette.neutralTitle)")
]))
check("tool rows, counts, chevrons and footnote use readable neutral ink roles", all([
    count(neutralSecondary, in: cards) == 5,
    cards.contains("Label(title, systemImage: CompatSymbol.resolve(image))\n                    .foregroundColor(R20BurnCardPalette.neutralTitle)"),
    count("R20BurnCardPalette.neutralTitle", in: cards) == 3
]))
check("memory row keeps adaptive neutral title and readable disclosure", all([
    cards.contains("Label(R20UIStrings.text(\"记忆\", \"Memory\"), systemImage: \"brain.head.profile\")"),
    cards.contains("Text(disclosure).font(.footnote).foregroundColor(R20BurnCardPalette.neutralSecondary)")
]))
check("burn-suppressed memory keeps its exact localized disclosure", all([
    burn.contains("已随阅后即焚关闭"),
    burn.contains("Turned off by Burn After Reading"),
    burn.contains("guard globalMemoryEnabled, !(isBurnEnabled && suppressMemoryForBurn) else { return false }"),
    burn.contains("if let readOnlyDisclosure { return R20UIStrings.text(readOnlyDisclosure")
]))
check("empty-card footprint stays max 380pt, two rounded groups, two paddings and 44pt rows", all([
    cards.contains(".frame(maxWidth: 380)"),
    cards.contains(".padding(.horizontal, 14).padding(.vertical, 8)"),
    cards.contains(".padding(.horizontal, 14).padding(.vertical, 4)"),
    count(".frame(minHeight: 44)", in: cards) == 4,
    cards.contains(".padding(.leading, 28).padding(.bottom, 10)")
]))
check("restyle introduces no animation or transition modifiers", all([
    !cards.contains(".animation("),
    !cards.contains(".transition(")
]))

// --- Behavioural regressions through the shipping wiring. ---
let skillRow = "toolRow(R20UIStrings.text(\"技能\", \"Skills\"), image: \"puzzlepiece.extension\", count: skillCount, action: onSkills)"
let mcpRow = "toolRow(\"MCP\", image: \"wrench.and.screwdriver\", count: mcpCount, action: onMCPs)"
check("all three rows remain tappable buttons during ON and OFF", all([
    cards.contains("Button(action: onMemory)"),
    cards.contains(".buttonStyle(.plain)"),
    cards.contains(skillRow),
    cards.contains(mcpRow),
    burn.contains("onSkills: { showSessionSkills = true }, onMCPs: { showSessionMCPs = true }"),
    burn.contains("onMemory: { showSessionMemory = true }"),
    !cards.contains(".disabled(usesPrivateUI"),
    !cards.contains(".allowsHitTesting")
]))
let memoryGate = ".disabled(!vm.r20MemoryPolicy.r20CanChangePreference)"
check("only the memory switch is gated by r20CanChangePreference", all([
    cards.contains(memoryGate),
    count("Button(action: onMemory)", in: cards) == 1,
    !between(cards, skillRow, mcpRow).contains(memoryGate)
]))
check("duration menu keeps presets and iOS 16-compatible clock/chevron", all([
    cards.contains("ForEach(BurnPreferences.presetDurations, id: \\.self)"),
    cards.contains("Image(systemName: \"clock\")"),
    cards.contains("Image(systemName: \"chevron.right\").font(.caption2)"),
    cards.contains(".contentShape(Rectangle())")
]))
// Native controls elsewhere in the app (settings Form, BurnOptionsView) are
// intentionally untouched; these tokens belong only to the blank cards.
check("other burn UI is not repainted or locked by this style", all([
    options.contains(".tint(.orange)"),
    !options.contains(warmRole),
    !options.contains(neutralRole),
    !settings.contains("R20BurnCardPalette"),
    strings.contains("burnTitle")
]))

if failed == 0 {
    print("ALL PASSED")
} else {
    print("\(failed) FAILED")
}
exit(failed == 0 ? 0 : 1)
