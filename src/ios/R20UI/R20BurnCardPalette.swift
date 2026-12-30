import SwiftUI
import UIKit

/// Adaptive colors for the blank chat's burn/tools cards.
///
/// Light warm surfaces are anchored on Bot's sampled peach (#FCEDE6).
/// Dark warm surfaces are opaque, low-luminance peach-browns rather than
/// alpha washes over a system gray, so text and accents keep their contrast.
enum R20BurnCardPalette {
    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
    }

    // MARK: Warm burn card (opaque gradient, top-leading to bottom-trailing)

    static let warmSurfaceTop = adaptive(light: 0xFCEDE6, dark: 0x3C241A)
    static let warmSurfaceBottom = adaptive(light: 0xF9E1D4, dark: 0x2D1B14)
    static let warmBorderTop = adaptive(light: 0xE5BFAF, dark: 0xA66F59)
    static let warmBorderBottom = adaptive(light: 0xD9A18F, dark: 0x8A5743)
    static let warmTitle = adaptive(light: 0x23150F, dark: 0xFCECE1)
    static let warmFlame = adaptive(light: 0xB53813, dark: 0xFF9A6C)
    static let warmSubtitle = adaptive(light: 0x6F5B52, dark: 0xD6BCAD)
    static let warmDivider = adaptive(light: 0xDBB4A3, dark: 0x795243)
    static let warmAccent = adaptive(light: 0x93401B, dark: 0xFFBE87)
    static let warmToggle = adaptive(light: 0xEA5523, dark: 0xF26A34)

    // MARK: Neutral cards (tools group and burn-off deck)

    static let neutralSurface = adaptive(light: 0xECECEC, dark: 0x252527)
    static let neutralTitle = adaptive(light: 0x1F1C1B, dark: 0xF5F2EF)
    static let neutralSecondary = adaptive(light: 0x676462, dark: 0xB6AEAC)
    static let neutralDivider = adaptive(light: 0xD8D3D0, dark: 0x3E3C3C)
}
