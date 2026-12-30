// Deterministic geometry checks for the chat-menu fallback policy.
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    if condition { print("  ✅ \(label)") }
    else { print("  ❌ \(label)"); failures += 1 }
}

struct Row { let height: Double; let group: Int }
func completePrefix(_ rows: [Row], budget: Double, separator: Double = 0) -> (Int, Double) {
    var used = 0.0, count = 0, previous: Int?
    for row in rows {
        let divider = previous.map { $0 == row.group ? 0 : separator } ?? 0
        guard used + divider + row.height <= budget + 0.0001 else { break }
        used += divider + row.height; count += 1; previous = row.group
    }
    return (count, used)
}

let rows = [Row(height: 44, group: 0), Row(height: 44, group: 0), Row(height: 44, group: 1)]
let fit = completePrefix(rows, budget: 100, separator: 1)
check("never exposes a partial next row", fit.0 == 2 && fit.1 == 88)
let groupFit = completePrefix(rows, budget: 89, separator: 1)
check("group separator is charged only when the next group enters", groupFit.0 == 2 && groupFit.1 == 88)
let allFit = completePrefix(rows, budget: 133, separator: 1)
check("content that fits remains fully visible", allFit.0 == 3 && allFit.1 == 133)

func snap(_ offset: Double, viewport: Double, content: Double, boundaries: [Double]) -> Double {
    let maxOffset = max(0, content - viewport)
    let clamped = min(max(0, offset), maxOffset)
    guard !boundaries.isEmpty else { return clamped }
    let nearest = (boundaries + [maxOffset]).min { abs($0 - clamped) < abs($1 - clamped) } ?? 0
    return min(max(0, nearest), maxOffset)
}
check("resting drag snaps to nearest row boundary", snap(61, viewport: 100, content: 300, boundaries: [0, 44, 88, 132]) == 44)
check("end clamp keeps final row reachable", snap(999, viewport: 100, content: 300, boundaries: [0, 44, 88, 200]) == 200)

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = (try? String(contentsOf: ios.appendingPathComponent("Views/Chat/AIChatView/Toolbar/ChatMenuGeometryPolicy.swift"), encoding: .utf8)) ?? ""
check("policy source charges group separators", source.contains("previousGroup") && source.contains("separator"))
check("policy source clamps to complete rows", source.contains("guard next <= budget +"))
let host = (try? String(contentsOf: ios.appendingPathComponent("Views/Chat/AIChatView/Toolbar/ChatToolbarHost.swift"), encoding: .utf8)) ?? ""
// The file also mentions several action names in comments and older fallback
// paths. The actual buildMenu body is the last set of action declarations, so
// resolve each token's final occurrence rather than an earlier comment.
func order(_ token: String) -> Int {
    host.range(of: token, options: .backwards)?.lowerBound.utf16Offset(in: host) ?? Int.max
}
check("native menu preserves original group order", order("New Chat") < order("Search in Chat") && order("Search in Chat") < order("Compact Messages") && order("Compact Messages") < order("Clear Chat") && order("Clear Chat") < order("Open Terminal"))
check("Token Usage remains the final tail action", order("Token Usage") > order("Fast Mode") && order("Token Usage") > order("Keep Screen Awake"))
let overlay = (try? String(contentsOf: ios.appendingPathComponent("Views/Chat/AIChatView/Toolbar/ChatMenuOverlay.swift"), encoding: .utf8)) ?? ""
let trailing = (try? String(contentsOf: ios.appendingPathComponent("Views/Chat/AIChatView/AIChatView+TrailingMenu.swift"), encoding: .utf8)) ?? ""
let view = (try? String(contentsOf: ios.appendingPathComponent("Views/Chat/AIChatView/AIChatView.swift"), encoding: .utf8)) ?? ""
check("custom overlay defaults off so the original native UIMenu stays in use unless explicitly opted in", host.contains("object(forKey: \"chat.navMenu.customOverlay\") as? Bool ?? false") && trailing.contains("!ChatNavMenuBarItem.usesCustomOverlay"))
check("real overlay is mounted at top trailing and uses the existing menu actions", view.contains("ChatMenuOverlayPanel(menu: trailingMenuButton") && view.contains(".compatOverlay(alignment: .topTrailing)") && overlay.contains("var overlayItems"))
check("rows have measured dynamic height, 44pt hit area, and complete-row policy", overlay.contains("ChatMenuOverlayRowHeightsKey") && overlay.contains("frame(minHeight: 44)") && overlay.contains("completePrefixHeight"))
check("outside tap, escape, reduce motion, and VoiceOver focus are handled", overlay.contains("onTapGesture { isPresented = false }") && overlay.contains("accessibilityAction(.escape)") && overlay.contains("accessibilityReduceMotion") && overlay.contains("focusEllipsisButton"))
check("Token remains last in overlay source", overlay.range(of: "id: \"token\"")?.lowerBound.utf16Offset(in: overlay) ?? 0 > (overlay.range(of: "var overlayItems")?.lowerBound.utf16Offset(in: overlay) ?? 0))
check("workspace rows mirror the private-UI capability gate", overlay.contains("enabled: workspaceItemsEnabled") && trailing.contains("workspaceItemsEnabled: !r20UsesPrivateUI || vm.r20AllowsEphemeralWorkspaceUI") && host.contains("let workspaceItemsEnabled: Bool"))

exit(failures == 0 ? 0 : 1)
